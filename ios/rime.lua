-- 联想候选删除恢复（配合 librime-predict）
-- 删除 = 撤销上一次上屏：
--   - 手机上一个删除键会产生多个 key 事件（实测 E,E,B,E）：
--     E（联想面板保持/恢复列表，不扣字数）
--     B（退格：扣 1 字并返回未处理，让仓删宿主文本 1 字）
--     E（若字已删完且有拼音编码，退回编码状态显示拼音候选）
--   - 上屏词来自拼音列表（如 zg → 中国）：逐字删完后退回 zg 候选
--   - 上屏词来自联想列表（如 L(中国) → 人 / 期刊）：保持 L(中国) 列表
--   - 联想面板第一个候选固定为空串，并把选中位置设为无效：
--     仓的符号键盘不经过 Rime，直接顶字上屏（取候选第一项/上屏预览），
--     空串 + 空预览可保证点 ? 等符号时只插入符号本身。
--   - 仓插入符号时会先清空一次组合（reset）。提交之后、面板仍显示时
--     再出现的清空说明宿主文本已被符号改写，此时作废撤销状态，
--     避免删除符号时错误地弹回拼音编码。

local pred_restore = {
  words = nil,     -- 用于恢复的候选列表
  pending = false, -- words 是否是上屏前的联想快照
  in_commit = false,
  panel = false,
  grace_left = 0,  -- 面板被客户端清空后允许回填的次数
  restoring = false,
  src_input = nil, -- 上屏前的那次编码（非联想词上屏时才有）
  remaining = 0,   -- 本次上屏内容还剩几个字没被删掉
  settled = false, -- 上屏引起的那次 composition 清空是否已经处理过
}

local TAG_PREDICTION = "prediction"
local TAG_RESTORE = "prediction_restore"
local TAG_PLACEHOLDER = "placeholder"
local KEY_BACKSPACE = 0xff08
local KEY_ESCAPE = 0xff1b
local K_REJECTED = 0
local K_ACCEPTED = 1
local K_NOOP = 2

local function clear_state()
  local state = pred_restore
  state.words = nil
  state.pending = false
  state.in_commit = false
  state.panel = false
  state.grace_left = 0
  state.src_input = nil
  state.remaining = 0
  state.settled = false
end

local function text_len(text)
  if not text or text == "" then return 0 end
  local ok, n = pcall(function() return utf8.len(text) end)
  if ok and n then return n end
  return 1
end

local function panel_kind(ctx)
  local seg = ctx.composition:back()
  if not seg then return nil end
  if seg:has_tag(TAG_RESTORE) then return "restore" end
  if seg:has_tag(TAG_PREDICTION) then return "predict" end
  return nil
end

local function suppress_auto_commit(ctx)
  local seg = ctx.composition:back()
  if seg then
    seg.selected_index = -1
  end
end

local function snapshot_words(seg)
  local words = {}
  if not seg or not seg.menu then return words end
  local menu = seg.menu
  local count = 0
  local ok = pcall(function() return menu:prepare(12) end)
  if ok then
    count = menu:candidate_count()
  else
    count = 0
  end
  for i = 0, count - 1 do
    local cand = menu:get_candidate_at(i)
    if cand and cand.text and cand.text ~= "" then
      words[#words + 1] = cand.text
    end
  end
  return words
end

local function push_restore_segment(ctx)
  local comp = ctx.composition
  while not comp:empty() do
    comp:pop_back()
  end
  local seg = Segment(0, 0)
  seg.tags = { [TAG_PLACEHOLDER] = true, [TAG_RESTORE] = true }
  comp:push_back(seg)
end

local function restore_panel(ctx, grace_left)
  local state = pred_restore
  state.grace_left = grace_left or 0
  state.restoring = true
  push_restore_segment(ctx)
  -- 清空 input 会触发引擎重新 Compose，TranslateSegments 会把
  -- selected_index 重置为 0，因此必须在清空之后再抑制自动上屏
  ctx.input = ""
  suppress_auto_commit(ctx)
  state.restoring = false
  state.panel = true
end

local function on_commit(ctx)
  local state = pred_restore
  local cand = ctx:get_selected_candidate()
  local text = ctx:get_commit_text()
  local n = text_len(text)
  if n == 0 and cand then
    n = text_len(cand.text)
  end
  state.remaining = n
  state.grace_left = 0
  state.panel = false
  state.settled = false
  if cand and cand.type == TAG_PREDICTION then
    -- 联想词上屏：恢复来源联想面板的列表
    local words = snapshot_words(ctx.composition:back())
    state.words = #words > 0 and words or nil
    state.pending = state.words ~= nil
    state.src_input = nil
    state.in_commit = true
  else
    -- 拼音等上屏：记住产词编码，删完退回编码状态
    local input = ctx.input
    state.words = nil
    state.pending = false
    state.src_input = (input ~= "" and input or nil)
    state.in_commit = false
  end
end

local function on_update(ctx)
  local state = pred_restore
  if state.restoring then return end
  if ctx.input ~= "" then
    clear_state()
    return
  end
  if ctx.composition:empty() then
    if not state.settled then
      -- 上屏本身触发的那次清空：撤销状态仍然有效
      state.settled = true
    elseif state.panel and state.grace_left == 0 then
      -- 提交之后又被客户端清空（如在联想面板上插入符号，
      -- 仓会先 reset 再插入）：宿主文本已不再等于上屏内容，
      -- 作废撤销状态，避免随后按删除时弹回拼音编码。
      -- grace_left > 0 说明这次清空是删除按键过程中的回填，
      -- 此时必须保留撤销状态。
      state.remaining = 0
      state.src_input = nil
      state.pending = false
      state.words = nil
    end
  end
  local kind = panel_kind(ctx)
  if kind then
    suppress_auto_commit(ctx)
    state.panel = true
    state.in_commit = false
    return
  end
  if ctx.composition:empty() then
    if state.in_commit then
      -- 上屏后的清空，交给 librime-predict 接龙
      state.in_commit = false
      state.panel = false
    elseif state.panel and (state.pending or state.grace_left > 0) then
      -- 面板被客户端清空（cleanComposition）：回填列表
      local g = state.grace_left > 0 and state.grace_left - 1 or 0
      state.pending = false
      restore_panel(ctx, g)
    else
      state.panel = false
      state.grace_left = 0
    end
  end
end

local function prediction_restore_init(env)
  local ctx = env.engine.context
  env.prediction_restore_commit_conn =
      ctx.commit_notifier:connect(function(c) on_commit(c) end)
  env.prediction_restore_update_conn =
      ctx.update_notifier:connect(function(c) on_update(c) end)
end

local function prediction_restore_fini(env)
  if env.prediction_restore_commit_conn then
    env.prediction_restore_commit_conn:disconnect()
    env.prediction_restore_commit_conn = nil
  end
  if env.prediction_restore_update_conn then
    env.prediction_restore_update_conn:disconnect()
    env.prediction_restore_update_conn = nil
  end
  clear_state()
  pred_restore.restoring = false
end

local function snapshot_for_panel(ctx)
  local state = pred_restore
  if state.pending and state.words then
    state.pending = false
    return
  end
  local words = snapshot_words(ctx.composition:back())
  if #words > 0 then
    state.words = words
  end
end

local function undo_to_input(ctx)
  local src = pred_restore.src_input
  clear_state()
  ctx.input = src
end

-- 返回 K_ACCEPTED / K_REJECTED；非面板返回 nil
local function handle_panel_backspace(ctx)
  local state = pred_restore
  local kind = panel_kind(ctx)
  if kind ~= "predict" and kind ~= "restore" then
    return nil
  end
  -- 若上一次按删除已把字删完、只差退回编码，这次退格执行退回
  if state.remaining <= 0 and state.src_input then
    undo_to_input(ctx)
    return K_ACCEPTED
  end
  if state.remaining > 0 then
    state.remaining = state.remaining - 1
  end
  if kind == "predict" then
    snapshot_for_panel(ctx)
  end
  -- 返回未处理，让仓删除宿主文本一个字
  restore_panel(ctx, 4)
  return K_REJECTED
end

-- 返回 K_ACCEPTED；非面板返回 nil
local function handle_panel_escape(ctx)
  local state = pred_restore
  local kind = panel_kind(ctx)
  if kind ~= "predict" and kind ~= "restore" then
    return nil
  end
  if state.remaining <= 0 and state.src_input then
    undo_to_input(ctx)
    return K_ACCEPTED
  end
  if kind == "predict" then
    snapshot_for_panel(ctx)
  end
  restore_panel(ctx, 4)
  return K_ACCEPTED
end


local function passthrough_text(code)
  if code == 0x20 then return " " end
  if code == 0xff0d or code == 0xff8d then return "\n" end
  if code == 0xff09 then return "\t" end
  if code >= 0x21 and code <= 0x7e then
    local c = string.char(code)
    if not c:match("[A-Za-z]") then
      return c
    end
  end
  return nil
end

local function pass_through(env, ctx, text)
  clear_state()
  env.engine:commit_text(text)
  ctx:clear()
end

local function prediction_restore_processor_func(key, env)
  if key:release() then return K_NOOP end
  local ctx = env.engine.context
  local code = key.keycode
  local kind = panel_kind(ctx)
  if kind then
    local text = passthrough_text(code)
    if text then
      pass_through(env, ctx, text)
      return K_ACCEPTED
    end
  end
  if code == KEY_BACKSPACE then
    local result = handle_panel_backspace(ctx)
    if result ~= nil then return result end
    return K_NOOP
  elseif code == KEY_ESCAPE then
    local result = handle_panel_escape(ctx)
    if result ~= nil then return result end
    clear_state()
    return K_NOOP
  end
  if kind then
    clear_state()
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
  local words = pred_restore.words
  if not words then return end
  for _, text in ipairs(words) do
    yield(Candidate(TAG_PREDICTION, seg.start, seg._end, text, ""))
  end
end

-- 面板第一项固定输出空串：符号键盘顶字上屏时取到空串，避免上屏联想词
function prediction_dummy_translator(input, seg, env)
  if input ~= "" then return end
  if seg:has_tag(TAG_PREDICTION) or seg:has_tag(TAG_RESTORE) then
    yield(Candidate(TAG_PREDICTION, seg.start, seg._end, "", ""))
  end
end
