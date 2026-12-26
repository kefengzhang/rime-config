-- rime.lua (v1.8.1)
-- 联想词删除恢复：缓存选择联想词之前的候选列表（最多 50 个，保留注释），删除时恢复
-- 本地离线 AI 推荐：通用聊天短语表 + 用户自定义表 + 用户习惯学习（见文件末尾）
-- 真机删除键会发 E,E,B,E，且仓会清空 composition，需要 update_notifier 回填

local prediction_cache = {
  words = nil,     -- 选择该联想词之前的候选列表
  panel = false,   -- 当前是否处于联想/恢复面板
  in_commit = false,
  grace_left = 0,  -- 删除触发的恢复被客户端清空后，允许回填的次数
  restoring = false,
  escape_stage = 0, -- 删除键 E,E,B,E 序列识别：0 无，1 首个 E，2 第二个 E
  escape_time = 0,  -- 上一次删除序列按键的毫秒时间戳
  src_input = nil,  -- 拼音词上屏前的编码，删完后恢复候选
  remaining = 0,    -- 拼音词上屏内容还剩几个字没被删掉
  commit_time = 0,  -- 最近一次上屏时间，删除恢复只在上屏后 1 秒内生效
  bypass = false,
}

local TAG_RESTORE = "prediction_restore"
local TAG_PLACEHOLDER = "placeholder"
local TAG_PREDICTION = "prediction"
local KEY_BACKSPACE = 0xff08
local KEY_ESCAPE = 0xff1b
local KEY_RETURN = 0xff0d
local KEY_KP_ENTER = 0xff8d
local K_REJECTED = 0
local K_ACCEPTED = 1
local K_NOOP = 2
local BURST_MS = 150
local RESTORE_WINDOW_MS = 1000
local PREDICTION_SNAPSHOT_MAX = 50

local function now_ms()
  if rime_api and rime_api.get_time_ms then
    local ok, t = pcall(rime_api.get_time_ms)
    if ok and t then return t end
  end
  return 0
end

local function text_len(text)
  if not text or text == "" then return 0 end
  local ok, n = pcall(function() return utf8.len(text) end)
  if ok and n then return n end
  return 1
end

local function clear_state()
  local s = prediction_cache
  s.words = nil
  s.in_commit = false
  s.panel = false
  s.grace_left = 0
  s.escape_stage = 0
  s.escape_time = 0
  s.src_input = nil
  s.remaining = 0
  s.commit_time = 0
end

local function restore_fresh(now)
  local s = prediction_cache
  if s.commit_time <= 0 or now <= 0 then return true end
  return (now - s.commit_time) <= RESTORE_WINDOW_MS
end

local function expire_restore(now)
  local s = prediction_cache
  if (s.words ~= nil or s.src_input ~= nil) and not restore_fresh(now) then
    clear_state()
  end
end

local function touch_restore(now)
  if now > 0 then prediction_cache.commit_time = now end
end

local function snapshot_words(ctx)
  local seg = ctx.composition:back()
  if not seg or not seg.menu then return nil end
  local words = {}
  local menu = seg.menu
  local count = 0
  local ok = pcall(function() return menu:prepare(PREDICTION_SNAPSHOT_MAX) end)
  if ok then count = menu:candidate_count() end
  for i = 0, count - 1 do
    local cand = menu:get_candidate_at(i)
    if cand and cand.text and cand.text ~= "" then
      words[#words + 1] = {
        text = cand.text,
        comment = cand.comment or "",
      }
    end
  end
  return #words > 0 and words or nil
end

local function panel_kind(ctx)
  local seg = ctx.composition:back()
  if not seg then return nil end
  if seg:has_tag(TAG_RESTORE) then return "restore" end
  if seg:has_tag(TAG_PREDICTION) then return "predict" end
  return nil
end

local function restore_panel(ctx, grace_left, prompt)
  local s = prediction_cache
  s.grace_left = grace_left or 0
  s.restoring = true
  local comp = ctx.composition
  while not comp:empty() do
    comp:pop_back()
  end
  local seg = Segment(0, 0)
  seg.tags = { [TAG_PLACEHOLDER] = true, [TAG_RESTORE] = true }
  if prompt then seg.prompt = prompt end
  comp:push_back(seg)
  ctx.input = ""
  s.restoring = false
  s.panel = true
end

-- 符号键盘直插宿主不经过 Rime，联想面板会残留；回车时清掉面板并把回车交还给宿主。
-- 用一次内部 Escape 让 Predictor 走 kDelete 清理，避免它清空后重新预测。
local function dismiss_panel(ctx, env)
  local s = prediction_cache
  s.restoring = true
  s.bypass = true
  clear_state()
  pcall(function()
    if env and env.engine then
      env.engine:process_key(KeyEvent(KEY_ESCAPE, 0))
    end
  end)
  local comp = ctx.composition
  while not comp:empty() do
    comp:pop_back()
  end
  ctx.input = ""
  s.bypass = false
  s.restoring = false
end

-- 上屏时缓存：选的是联想词，保存上屏前的候选列表
local function on_commit(ctx)
  local s = prediction_cache
  local cand = ctx:get_selected_candidate()
  local text = ctx:get_commit_text()
  local n = text_len(text)
  if n == 0 and cand then n = text_len(cand.text) end
  s.remaining = n
  s.grace_left = 0
  s.panel = false
  s.escape_stage = 0
  s.escape_time = 0
  s.commit_time = now_ms()
  if cand and cand.type == TAG_PREDICTION then
    local words = snapshot_words(ctx)
    s.words = words or s.words
    s.src_input = nil
    s.in_commit = true
  else
    local input = ctx.input
    s.words = nil
    s.in_commit = false
    s.src_input = (input ~= "" and input or nil)
  end
end

local function on_update(ctx)
  local s = prediction_cache
  if s.restoring then return end
  expire_restore(now_ms())
  if ctx.input ~= "" then
    clear_state()
    return
  end
  local kind = panel_kind(ctx)
  if kind then
    s.panel = true
    s.in_commit = false
    return
  end
  if ctx.composition:empty() then
    if s.in_commit then
      -- 上屏后的自然清空，交给 librime-predict 接龙
      s.in_commit = false
      s.panel = false
    elseif s.panel and s.grace_left > 0 then
      -- 删除触发的恢复被客户端清空（cleanComposition）：回填
      local g = s.grace_left - 1
      local keep_prompt = (s.src_input and s.remaining > 0) and " " or nil
      restore_panel(ctx, g, keep_prompt)
    else
      s.panel = false
      s.grace_left = 0
    end
  end
end

function prediction_restore_init(env)
  local ctx = env.engine.context
  env.prediction_restore_commit_conn =
      ctx.commit_notifier:connect(function(c) on_commit(c) end)
  env.prediction_restore_update_conn =
      ctx.update_notifier:connect(function(c) on_update(c) end)
end

function prediction_restore_fini(env)
  if env.prediction_restore_commit_conn then
    env.prediction_restore_commit_conn:disconnect()
    env.prediction_restore_commit_conn = nil
  end
  if env.prediction_restore_update_conn then
    env.prediction_restore_update_conn:disconnect()
    env.prediction_restore_update_conn = nil
  end
  clear_state()
  prediction_cache.restoring = false
end

-- 删除键让 predictor 记住了 kDelete；发一个无副作用的释放键复位，否则从恢复面板选词后不会再接龙
local function reset_predictor(env)
  if not env or not env.engine then return end
  pcall(function()
    env.engine:process_key(KeyEvent(0, 0x40000000))
  end)
end

local function finish_input(ctx)
  local src = prediction_cache.src_input
  clear_state()
  ctx.input = src
end

local function hold_placeholder(ctx)
  local s = prediction_cache
  s.escape_stage = 0
  s.escape_time = 0
  restore_panel(ctx, 4, " ")
end

local function prediction_restore_processor_func(key, env)
  if key:release() then return K_NOOP end
  if prediction_cache.bypass then return K_NOOP end
  local ctx = env.engine.context
  local code = key.keycode
  local s = prediction_cache
  local now = now_ms()
  expire_restore(now)
  local kind = panel_kind(ctx)
  if s.escape_stage > 0 and s.escape_time > 0 and now > s.escape_time
      and now - s.escape_time > BURST_MS then
    clear_state()
  end

  if (code == KEY_RETURN or code == KEY_KP_ENTER) and kind then
    dismiss_panel(ctx, env)
    return K_REJECTED
  end

  if code == KEY_ESCAPE then
    -- 删除键尾部 Escape：占位组合态里，删完则恢复原编码，未删完则保持占位
    if kind == "restore" and s.src_input then
      if s.remaining <= 0 then
        finish_input(ctx)
      else
        hold_placeholder(ctx)
        touch_restore(now)
      end
      reset_predictor(env)
      return K_ACCEPTED
    end
    local active = s.words ~= nil or s.src_input ~= nil
    if not active then
      s.escape_stage = 0
      s.escape_time = 0
      return K_NOOP
    end
    if s.escape_stage >= 2 then
      if s.words then
        s.escape_stage = 0
        s.escape_time = 0
        restore_panel(ctx, 4)
        touch_restore(now)
        reset_predictor(env)
        return K_ACCEPTED
      end
      if s.src_input and s.remaining <= 0 then
        finish_input(ctx)
        reset_predictor(env)
        return K_ACCEPTED
      end
      if s.src_input then
        s.escape_stage = 0
        s.escape_time = 0
        touch_restore(now)
        return K_ACCEPTED
      end
      s.escape_stage = 0
      s.escape_time = 0
      return K_NOOP
    end
    -- 首个 Escape 交给原生清空：仓点符号键只发一次 Escape，
    -- 若在此恢复面板会让符号键按预览把“的”一起上屏
    if s.escape_stage == 0 and kind then
      s.grace_left = 0
    end
    s.escape_stage = s.escape_stage + 1
    s.escape_time = now
    return K_NOOP
  end

  if code == KEY_BACKSPACE then
    if kind then
      if s.words then
        restore_panel(ctx, 4)
        if clover_ai_note_delete then clover_ai_note_delete() end
        touch_restore(now)
        reset_predictor(env)
        return K_REJECTED
      end
      if s.src_input then
        if s.remaining > 0 then
          s.remaining = s.remaining - 1
        end
        if clover_ai_note_delete then clover_ai_note_delete() end
        s.escape_stage = 2
        s.escape_time = now
        touch_restore(now)
        if s.remaining <= 0 then
          -- 清空占位让宿主删掉最后一个字，尾部 Escape 再恢复编码
          local comp = ctx.composition
          while not comp:empty() do
            comp:pop_back()
          end
          s.grace_left = 0
        else
          reset_predictor(env)
          ctx.input = ""
        end
        reset_predictor(env)
        return K_REJECTED
      end
      return K_NOOP
    end
    if s.words and s.escape_stage >= 2 then
      restore_panel(ctx, 4)
      if clover_ai_note_delete then clover_ai_note_delete() end
      s.escape_time = now
      touch_restore(now)
      reset_predictor(env)
      return K_REJECTED
    end
    if s.src_input then
      if s.remaining > 0 then
        s.remaining = s.remaining - 1
      end
      if clover_ai_note_delete then clover_ai_note_delete() end
      s.escape_stage = 2
      s.escape_time = now
      touch_restore(now)
      reset_predictor(env)
      if s.remaining > 0 then
        -- 恢复真正的联想面板：下一次删除才会被仓识别为联想模式并删掉宿主文字
        ctx.input = ""
      end
      return K_REJECTED
    end
    s.escape_stage = 0
    s.escape_time = 0
    return K_NOOP
  end

  s.escape_stage = 0
  s.escape_time = 0
  if s.src_input then
    s.src_input = nil
    s.remaining = 0
  end
  return K_NOOP
end

prediction_restore_processor = {
  init = prediction_restore_init,
  fini = prediction_restore_fini,
  func = prediction_restore_processor_func,
}

function prediction_restore_translator(input, seg, env)
  if input ~= "" then return end
  if not seg:has_tag(TAG_RESTORE) then return end
  local words = prediction_cache.words
  if not words then return end
  for _, item in ipairs(words) do
    if type(item) == "table" then
      yield(Candidate(TAG_PREDICTION, seg.start, seg._end, item.text, item.comment or ""))
    elseif type(item) == "string" then
      yield(Candidate(TAG_PREDICTION, seg.start, seg._end, item, ""))
    end
  end
end

-- ===== 本地离线 AI 推荐 =====
-- 内置表：clover_ai_base.tsv（通用聊天短语，上下文 -> 下一个词/短语）
-- 用户表：用户目录 clover_ai_user.tsv（优先级高于内置表，可混合中英文/数字/emoji）
-- 个人学习：本地 LevelDB clover_ai_learn.userdb（按上下文记录，带衰减）
-- 严格离线：只读本地文件与本地数据库，不发任何网络请求。

local TAG_AI_PREDICTION = "ai_prediction"
local AI_MAX_CANDIDATES = 50
local AI_MAX_LEARNED = 24
local AI_MAX_LEARNED_ENTRIES = 24
local AI_MAX_SCORE = 99
local AI_AGREE_BONUS = 5
local AI_DECAY_STEP = 1
local AI_LEARNED_PANEL_MIN_SCORE = 3
local AI_MAX_CONTEXT_LEN = 32
local AI_MAX_LEARNABLE_LEN = 16
local AI_CONTEXT_KEY_MAX_LEN = 10
local AI_CONTEXT_SUFFIX_MAX = 4
local AI_CONTEXT_BIGRAM_PART = 5

local ai_state = {
  base = nil,
  base_loaded = false,
  db = nil,
  db_checked = false,
  learn = {},
  learn_keys = 0,
  hist = {},
  pending = false,
  creating = false,
}

local function ai_trim(s)
  if not s then return "" end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function ai_tail(text, max_len)
  if not text or text == "" then return "" end
  local n = text_len(text)
  if n <= max_len then return text end
  local ok, pos = pcall(function() return utf8.offset(text, n - max_len + 1) end)
  if ok and pos and pos > 0 then return text:sub(pos) end
  return text
end

local function ai_is_meaningful_text(text, max_len)
  if not text then return false end
  local t = ai_trim(text)
  if t == "" then return false end
  local n = text_len(t)
  if n < 1 or (max_len and n > max_len) then return false end
  local ok, res = pcall(function()
    local has_word = false
    for _, cp in utf8.codes(t) do
      if cp < 0x20 or cp == 0x7F then
        return false
      end
      if (cp >= 0x30 and cp <= 0x39)
          or (cp >= 0x41 and cp <= 0x5A)
          or (cp >= 0x61 and cp <= 0x7A)
          or (cp >= 0x3400 and cp <= 0x4DBF)
          or (cp >= 0x4E00 and cp <= 0x9FFF)
          or (cp >= 0x1F000 and cp <= 0x1FAFF) then
        has_word = true
      end
    end
    return has_word
  end)
  return ok and res == true
end

local function ai_data_dirs()
  local dirs = {}
  local seen = {}
  if rime_api then
    for _, fn in ipairs({ "get_user_data_dir", "get_shared_data_dir", "get_staging_dir" }) do
      local f = rime_api[fn]
      if f then
        local ok, d = pcall(f)
        if ok and type(d) == "string" and d ~= "" and not seen[d] then
          seen[d] = true
          dirs[#dirs + 1] = d
        end
      end
    end
  end
  return dirs
end

local function ai_read_lines(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local lines = {}
  for line in f:lines() do
    lines[#lines + 1] = line:gsub("\r$", "")
  end
  f:close()
  return lines
end

local function ai_parse_table(path)
  local lines = ai_read_lines(path)
  if not lines then return nil end
  local map = {}
  for _, line in ipairs(lines) do
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local fields = {}
      for part in (line .. "\t"):gmatch("([^\t]*)\t") do
        fields[#fields + 1] = part
      end
      local ctx = ai_trim(fields[1])
      if ctx ~= "" then
        local list = map[ctx]
        if not list then
          list = {}
          map[ctx] = list
        end
        for i = 2, #fields do
          local cand = ai_trim(fields[i])
          if cand ~= "" then
            local dup = false
            for _, e in ipairs(list) do
              if e == cand then dup = true; break end
            end
            if not dup and #list < AI_MAX_CANDIDATES then
              list[#list + 1] = cand
            end
          end
        end
      end
    end
  end
  return map
end

local function ai_merge_lists(first, second)
  local merged = {}
  local seen = {}
  local function push(c)
    if c and c ~= "" and not seen[c] and #merged < AI_MAX_CANDIDATES then
      seen[c] = true
      merged[#merged + 1] = c
    end
  end
  for _, c in ipairs(first or {}) do push(c) end
  for _, c in ipairs(second or {}) do push(c) end
  return merged
end

local function ai_load_base()
  if ai_state.base_loaded then return end
  ai_state.base_loaded = true
  local base = nil
  local user = nil
  for _, dir in ipairs(ai_data_dirs()) do
    if not base then
      base = ai_parse_table(dir .. "/clover_ai_base.tsv")
    end
    local u = ai_parse_table(dir .. "/clover_ai_user.tsv")
    if u then
      if not user then
        user = u
      else
        for ctx, list in pairs(u) do
          if not user[ctx] then
            user[ctx] = list
          else
            user[ctx] = ai_merge_lists(user[ctx], list)
          end
        end
      end
    end
  end
  base = base or {}
  if user then
    for ctx, ulist in pairs(user) do
      base[ctx] = ai_merge_lists(ulist, base[ctx])
    end
  end
  ai_state.base = base
end

local function ai_open_db()
  if ai_state.db_checked then return ai_state.db end
  ai_state.db_checked = true
  local ok, db = pcall(LevelDb, "clover_ai_learn")
  if ok and db then
    local ok2, opened = pcall(function() return db:open() end)
    if ok2 and opened then
      ai_state.db = db
    end
  end
  return ai_state.db
end

local function ai_decode_learn(value)
  local map = {}
  if not value or value == "" then return map end
  for line in value:gmatch("[^\n]+") do
    local text, score = line:match("^([^\t]+)\t(%d+)$")
    if text and score then map[text] = tonumber(score) end
  end
  return map
end

local function ai_encode_learn(map)
  local entries = {}
  for text, score in pairs(map) do
    if score and score > 0 then
      entries[#entries + 1] = { text = text, score = score }
    end
  end
  table.sort(entries, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.text < b.text
  end)
  local parts = {}
  for i = 1, math.min(#entries, AI_MAX_LEARNED_ENTRIES) do
    local e = entries[i]
    parts[#parts + 1] = e.text .. "\t" .. tostring(e.score)
  end
  return table.concat(parts, "\n")
end

local function ai_get_learn(key)
  local cached = ai_state.learn[key]
  if cached then return cached end
  if ai_state.learn_keys >= 512 then
    ai_state.learn = {}
    ai_state.learn_keys = 0
  end
  local map = {}
  local db = ai_open_db()
  if db then
    local ok, value = pcall(function() return db:fetch(key) end)
    if ok and value then map = ai_decode_learn(value) end
  end
  ai_state.learn[key] = map
  ai_state.learn_keys = ai_state.learn_keys + 1
  return map
end

local function ai_record(key, text, delta)
  local map = ai_get_learn(key)
  local remove = {}
  for other, score in pairs(map) do
    if other ~= text and AI_DECAY_STEP > 0 then
      local decayed = (tonumber(score) or 0) - AI_DECAY_STEP
      if decayed > 0 then
        map[other] = decayed
      else
        remove[#remove + 1] = other
      end
    end
  end
  for _, other in ipairs(remove) do map[other] = nil end
  local score = (map[text] or 0) + delta
  if score > AI_MAX_SCORE then score = AI_MAX_SCORE end
  map[text] = score
  local encoded = ai_encode_learn(map)
  map = ai_decode_learn(encoded)
  ai_state.learn[key] = map
  local db = ai_open_db()
  if db then
    pcall(function() db:update(key, encoded) end)
  end
end

local function ai_context_keys(hist)
  local keys = {}
  local seen = {}
  local function add(key)
    if key and key ~= "" and not seen[key] and text_len(key) <= AI_CONTEXT_KEY_MAX_LEN then
      seen[key] = true
      keys[#keys + 1] = key
    end
  end
  local n = #hist
  if n == 0 then return keys end
  local last = ai_trim(hist[n])
  if last == "" then return keys end
  if n >= 2 then
    local prev = ai_trim(hist[n - 1])
    if prev ~= "" then
      add(ai_tail(prev, AI_CONTEXT_BIGRAM_PART) .. ai_tail(last, AI_CONTEXT_BIGRAM_PART))
    end
  end
  local last_len = text_len(last)
  if last_len <= AI_CONTEXT_KEY_MAX_LEN then
    add(last)
  else
    add(ai_tail(last, AI_CONTEXT_KEY_MAX_LEN))
  end
  local max_suffix = math.min(last_len, AI_CONTEXT_SUFFIX_MAX)
  for l = max_suffix, 1, -1 do
    add(ai_tail(last, l))
  end
  return keys
end

local function ai_lookup(hist)
  ai_load_base()
  local base = ai_state.base or {}
  local keys = ai_context_keys(hist or ai_state.hist)
  local learned_scores = {}
  local base_list = {}
  local base_seen = {}
  for ki, key in ipairs(keys) do
    local map = ai_get_learn(key)
    local bonus = (ki == 1 and #keys > 1) and 1 or 0
    for text, score in pairs(map) do
      learned_scores[text] = (learned_scores[text] or 0) + score + bonus
    end
    local list = base[key]
    if list then
      for _, text in ipairs(list) do
        if not base_seen[text] then
          base_seen[text] = true
          base_list[#base_list + 1] = text
        end
      end
    end
  end
  local learned = {}
  for text, score in pairs(learned_scores) do
    learned[#learned + 1] = { text = text, score = score }
  end
  table.sort(learned, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.text < b.text
  end)
  return { learned = learned, base = base_list }
end

local function ai_hist_for(ctx)
  if #ai_state.hist > 0 then return ai_state.hist end
  local hist = {}
  local ok, back = pcall(function() return ctx.commit_history:back() end)
  if ok and back and ai_is_meaningful_text(back.text, AI_MAX_CONTEXT_LEN) then
    hist[1] = ai_tail(ai_trim(back.text), AI_MAX_CONTEXT_LEN)
  end
  return hist
end

-- 删除已上屏文字时同步上下文（由 prediction_restore 的删除分支调用）
function clover_ai_note_delete()
  local hist = ai_state.hist
  local n = #hist
  if n == 0 then return end
  local last = hist[n]
  local len = text_len(last)
  if len <= 1 then
    hist[n] = nil
  else
    local ok, pos = pcall(function() return utf8.offset(last, len) end)
    if ok and pos and pos > 1 then
      hist[n] = last:sub(1, pos - 1)
    else
      hist[n] = nil
    end
  end
end

local function ai_on_commit(ctx)
  local s = ai_state
  if not ctx:get_option("ai_prediction") then
    s.pending = false
    return
  end
  local seg = ctx.composition:back()
  local from_restore = seg and seg:has_tag(TAG_RESTORE) or false
  local cand = ctx:get_selected_candidate()
  local text = ctx:get_commit_text()
  if (not text or text == "") and cand then text = cand.text end
  text = text or ""
  local ctype = (cand and cand.type) or "raw"
  if ctype == "punct" then
    -- 标点作为边界但保留上一段上下文，便于后续继续联想
    s.pending = false
    return
  end
  if ctype == "raw" or ctype == "thru" then
    s.hist = {}
    s.pending = false
    return
  end
  if not ai_is_meaningful_text(text, AI_MAX_CONTEXT_LEN) then
    s.hist = {}
    s.pending = false
    return
  end
  local hist_text = ai_trim(text)
  if not from_restore and ai_is_meaningful_text(hist_text, AI_MAX_LEARNABLE_LEN) then
    local keys = ai_context_keys(s.hist)
    local delta = (ctype == TAG_PREDICTION) and 2 or 1
    for _, key in ipairs(keys) do
      ai_record(key, hist_text, delta)
    end
  end
  if text_len(hist_text) > AI_MAX_CONTEXT_LEN then
    hist_text = ai_tail(hist_text, AI_MAX_CONTEXT_LEN)
  end
  -- 恢复面板再次选词不重复学习，但宿主文本已重新出现，需要同步上下文
  if #s.hist >= 2 then
    s.hist = { s.hist[#s.hist], hist_text }
  else
    s.hist[#s.hist + 1] = hist_text
  end
  s.pending = true
end

local function ai_on_update(ctx)
  local s = ai_state
  if s.creating then return end
  if ctx.input ~= "" then
    s.pending = false
    return
  end
  if not s.pending then return end
  if not ctx:get_option("ai_prediction") then
    s.pending = false
    return
  end
  local seg = ctx.composition:back()
  if seg then
    if seg:has_tag(TAG_PREDICTION) or seg:has_tag(TAG_RESTORE) then
      s.pending = false
    end
    return
  end
  if #s.hist == 0 then
    s.pending = false
    return
  end
  local look = ai_lookup(s.hist)
  local can_create = #look.base > 0
  if not can_create and #look.learned > 0 and look.learned[1].score >= AI_LEARNED_PANEL_MIN_SCORE then
    can_create = true
  end
  -- 原生预测没有生成面板时才补建联想，避免覆盖 predict.db
  if not can_create then
    s.pending = false
    return
  end
  s.pending = false
  s.creating = true
  local comp = ctx.composition
  local seg2 = Segment(0, 0)
  seg2.tags = {
    [TAG_PLACEHOLDER] = true,
    [TAG_PREDICTION] = true,
    [TAG_AI_PREDICTION] = true,
  }
  comp:push_back(seg2)
  ctx.input = ""
  s.creating = false
end

local function ai_native_score(rank)
  return 100 * (0.9 ^ (rank - 1))
end

local function ai_base_score(rank)
  return 85 * (0.92 ^ (rank - 1))
end

local function ai_learned_score(score)
  local s = 60 + (tonumber(score) or 0) * 10
  if s > 100 then s = 100 end
  return s
end

local function ai_add_scored(pool, order, text, score, cand)
  if not text or text == "" then return end
  local e = pool[text]
  if not e then
    order[#order + 1] = text
    pool[text] = {
      text = text,
      score = score,
      sources = 1,
      order = #order,
      cand = cand,
    }
  else
    e.sources = e.sources + 1
    if score > e.score then e.score = score end
    if not e.cand and cand then e.cand = cand end
  end
end

local function ai_sort_scored(pool, order, limit)
  local list = {}
  for _, text in ipairs(order) do
    local e = pool[text]
    local total = e.score
    if e.sources >= 2 then total = total + AI_AGREE_BONUS end
    list[#list + 1] = { text = text, cand = e.cand, score = total, order = e.order }
  end
  table.sort(list, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.order < b.order
  end)
  if limit and #list > limit then
    for i = #list, limit + 1, -1 do list[i] = nil end
  end
  return list
end

local function ai_ranked_candidates(hist)
  local look = ai_lookup(hist)
  local pool = {}
  local order = {}
  for i, item in ipairs(look.learned) do
    if i > AI_MAX_LEARNED then break end
    ai_add_scored(pool, order, item.text, ai_learned_score(item.score), nil)
  end
  for i, text in ipairs(look.base) do
    ai_add_scored(pool, order, text, ai_base_score(i), nil)
  end
  local out = {}
  for _, e in ipairs(ai_sort_scored(pool, order, AI_MAX_CANDIDATES)) do
    out[#out + 1] = e.text
  end
  return out
end

function ai_predict_translator(input, seg, env)
  if input ~= "" then return end
  if not seg:has_tag(TAG_AI_PREDICTION) then return end
  local ctx = env.engine.context
  if not ctx:get_option("ai_prediction") then return end
  local list = ai_ranked_candidates(ai_hist_for(ctx))
  for _, text in ipairs(list) do
    yield(Candidate(TAG_PREDICTION, seg.start, seg._end, text, ""))
  end
end

local function ai_predict_tags_match(seg, env)
  return seg and seg:has_tag(TAG_PREDICTION)
end

local function ai_predict_filter_func(input, env)
  local ctx = env.engine.context
  local seg = ctx.composition:back()
  local existing = {}
  local existing_seen = {}
  for cand in input:iter() do
    local text = cand.text
    if text and text ~= "" and not existing_seen[text] then
      existing_seen[text] = true
      existing[#existing + 1] = cand
    end
  end
  if not seg or seg:has_tag(TAG_AI_PREDICTION) or not ctx:get_option("ai_prediction") then
    for _, c in ipairs(existing) do yield(c) end
    return
  end
  local look = ai_lookup(ai_hist_for(ctx))
  local learned = look.learned
  local base = look.base
  if #learned == 0 and #base == 0 then
    for _, c in ipairs(existing) do yield(c) end
    return
  end
  local pool = {}
  local order = {}
  for i, c in ipairs(existing) do
    ai_add_scored(pool, order, c.text, ai_native_score(i), c)
  end
  for i, item in ipairs(learned) do
    if i > AI_MAX_LEARNED then break end
    ai_add_scored(pool, order, item.text, ai_learned_score(item.score), nil)
  end
  for i, text in ipairs(base) do
    ai_add_scored(pool, order, text, ai_base_score(i), nil)
  end
  for _, e in ipairs(ai_sort_scored(pool, order, AI_MAX_CANDIDATES)) do
    yield(e.cand or Candidate(TAG_PREDICTION, seg.start, seg._end, e.text, ""))
  end
end

ai_predict_filter = {
  func = ai_predict_filter_func,
  tags_match = ai_predict_tags_match,
}

local function ai_recommend_init(env)
  local ctx = env.engine.context
  ai_state.hist = {}
  ai_state.pending = false
  ai_state.creating = false
  env.ai_commit_conn = ctx.commit_notifier:connect(function(c) ai_on_commit(c) end)
  env.ai_update_conn = ctx.update_notifier:connect(function(c) ai_on_update(c) end)
end

local function ai_recommend_fini(env)
  if env.ai_commit_conn then
    env.ai_commit_conn:disconnect()
    env.ai_commit_conn = nil
  end
  if env.ai_update_conn then
    env.ai_update_conn:disconnect()
    env.ai_update_conn = nil
  end
  if ai_state.db then
    pcall(function() ai_state.db:close() end)
    ai_state.db = nil
    ai_state.db_checked = false
  end
  ai_state.hist = {}
  ai_state.pending = false
  ai_state.creating = false
end

ai_recommend_processor = {
  init = ai_recommend_init,
  fini = ai_recommend_fini,
  func = function(key, env) return K_NOOP end,
}

