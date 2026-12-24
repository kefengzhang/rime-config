-- rime.lua (v1.6.0)
-- 联想词删除恢复：缓存选择联想词之前的候选列表，删除时恢复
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
end

local function snapshot_words(ctx)
  local seg = ctx.composition:back()
  if not seg or not seg.menu then return nil end
  local words = {}
  local menu = seg.menu
  local count = 0
  local ok = pcall(function() return menu:prepare(10) end)
  if ok then count = menu:candidate_count() end
  for i = 0, count - 1 do
    local cand = menu:get_candidate_at(i)
    if cand and cand.text and cand.text ~= "" then
      words[#words + 1] = cand.text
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
  local kind = panel_kind(ctx)
  local s = prediction_cache
  local now = now_ms()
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
        reset_predictor(env)
        return K_REJECTED
      end
      if s.src_input then
        if s.remaining > 0 then
          s.remaining = s.remaining - 1
        end
        s.escape_stage = 2
        s.escape_time = now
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
      s.escape_time = now
      reset_predictor(env)
      return K_REJECTED
    end
    if s.src_input then
      if s.remaining > 0 then
        s.remaining = s.remaining - 1
      end
      s.escape_stage = 2
      s.escape_time = now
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
  for _, text in ipairs(words) do
    yield(Candidate(TAG_PREDICTION, seg.start, seg._end, text, ""))
  end
end
