local OctoBuffer = require("octo.model.octo-buffer").OctoBuffer
local utils = require "octo.utils"
local vim = vim

local M = {}

---@type integer?
M.float_winid = nil

---@return boolean
function M.uses_float()
  return require("octo.config").values.reviews.thread_window == "float"
end

function M.close_float()
  if M.float_winid and vim.api.nvim_win_is_valid(M.float_winid) then
    pcall(vim.api.nvim_win_close, M.float_winid, true)
  end
  M.float_winid = nil
end

---Open a floating window over the diff for a thread buffer
---@param bufnr integer
---@param title string
---@param enter boolean
---@return integer
function M.open_float(bufnr, title, enter)
  M.close_float()
  local width = math.min(100, math.floor(vim.o.columns * 0.7))
  local height = math.max(10, math.floor(vim.o.lines * 0.4))
  local winid = vim.api.nvim_open_win(bufnr, enter, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "center",
  })
  for opt, value in pairs {
    diff = false,
    scrollbind = false,
    cursorbind = false,
    foldenable = false,
    foldcolumn = "0",
    wrap = true,
  } do
    vim.api.nvim_set_option_value(opt, value, { win = winid, scope = "local" })
  end
  M.float_winid = winid
  return winid
end

---Show a thread buffer next to the diff: in the alternative diff window or in a float
---@param thread_buffer OctoBuffer
---@param split OctoSplit
---@param file FileEntry
---@param opts { enter: boolean, title: string }
---@return integer? winid
function M.present_thread_buffer(thread_buffer, split, file, opts)
  local file_win = file:get_win(split)
  local close = function()
    M.hide_thread_buffer(split, file)
    if vim.api.nvim_win_is_valid(file_win) then
      vim.api.nvim_set_current_win(file_win)
    end
  end

  if M.uses_float() then
    local winid = M.open_float(thread_buffer.bufnr, opts.title, opts.enter)
    thread_buffer:configure()
    vim.keymap.set("n", "q", close, { buffer = thread_buffer.bufnr, nowait = true })
    return winid
  end

  local alt_win = file:get_alternative_win(split)
  if not vim.api.nvim_win_is_valid(alt_win) then
    return nil
  end
  vim.api.nvim_win_set_buf(alt_win, thread_buffer.bufnr)
  if opts.enter then
    vim.api.nvim_set_current_win(alt_win)
  end
  thread_buffer:configure()
  vim.keymap.set("n", "q", close, { buffer = thread_buffer.bufnr })
  vim.api.nvim_buf_call(thread_buffer.bufnr, function()
    vim.cmd [[diffoff!]]
  end)
  return alt_win
end

---Show review threads under cursor if there are any
---@param jump_to_buffer boolean
function M.show_review_threads(jump_to_buffer)
  -- This function is called from a very broad CursorHold event
  -- Check if we are in a diff buffer and otherwise return early
  local bufnr = vim.api.nvim_get_current_buf()
  local split, path = utils.get_split_and_path(bufnr)
  if not split or not path then
    -- not on a diff buffer
    return
  end

  local review = require("octo.reviews").get_current_review()
  if not review then
    -- cant find an active review
    return
  end

  local file = review.layout:get_current_file()
  if not file then
    -- cant find the changed file metadata
    return
  end

  local pr = file.pull_request
  local review_level = review:get_level()
  ---@type octo.ReviewThread[]
  local threads = vim.tbl_values(review.threads)
  local line = vim.api.nvim_win_get_cursor(0)[1]

  -- get threads associated with current line
  local threads_at_cursor = {}
  for _, thread in ipairs(threads) do
    if
      review_level == "PR"
      and utils.is_thread_placed_in_buffer(thread, bufnr)
      and thread.startLine <= line
      and thread.line >= line
    then
      table.insert(threads_at_cursor, thread)
    elseif review_level == "COMMIT" then
      for _, comment in ipairs(thread.comments.nodes) do
        if
          review.layout.right.commit == comment.originalCommit.oid
          and utils.is_thread_placed_in_buffer(thread, bufnr)
          and thread.originalLine == line
        then
          table.insert(threads_at_cursor, thread)
          break
        end
      end
    end
  end

  -- render thread buffer if there are threads at the current line
  if #threads_at_cursor > 0 then
    review.layout:ensure_layout()
    if M.uses_float() and not jump_to_buffer then
      return
    end
    local thread_buffer = M.create_thread_buffer(threads_at_cursor, pr.repo, pr.number, split, file.path)
    if thread_buffer then
      table.insert(file.associated_bufs, thread_buffer.bufnr)
      local winid = M.present_thread_buffer(thread_buffer, split, file, {
        enter = jump_to_buffer,
        title = "Threads · q closes",
      })
      if winid and not M.uses_float() then
        vim.api.nvim_buf_call(thread_buffer.bufnr, function()
          pcall(vim.cmd.normal, "]c")
        end)
      end
    end
  else
    -- no threads at the current line, hide the thread buffer
    M.hide_thread_buffer(split, file)
  end
end

---@param split OctoSplit
---@param file FileEntry
function M.hide_thread_buffer(split, file)
  if M.uses_float() then
    M.close_float()
    return
  end
  local alt_buf = file:get_alternative_buf(split)
  local alt_win = file:get_alternative_win(split)
  if vim.api.nvim_win_is_valid(alt_win) and vim.api.nvim_buf_is_valid(alt_buf) then
    local current_alt_bufnr = vim.api.nvim_win_get_buf(alt_win)
    if current_alt_bufnr ~= alt_buf then
      -- if we are not showing the corresponding alternative diff buffer, do so
      vim.api.nvim_win_set_buf(alt_win, alt_buf)

      -- Save cursor position before show_diff (which scrolls to sync windows)
      local current_win = vim.api.nvim_get_current_win()
      local cursor_pos = vim.api.nvim_win_get_cursor(current_win)

      -- show the diff
      file:show_diff()

      -- Restore cursor position (show_diff scrolls which can disrupt cursor)
      if vim.api.nvim_win_is_valid(current_win) then
        pcall(vim.api.nvim_win_set_cursor, current_win, cursor_pos)
      end
    end
  end
end

---Create a thread buffer
---@param threads ReviewThread[]
---@param repo string
---@param number integer
---@param side string
---@param path string
---@return OctoBuffer | nil
function M.create_thread_buffer(threads, repo, number, side, path)
  local current_review = require("octo.reviews").get_current_review()
  if not current_review then
    return
  end

  if not vim.startswith(path, "/") then
    path = "/" .. path
  end
  local line = threads[1].originalStartLine ~= vim.NIL and threads[1].originalStartLine or threads[1].originalLine
  local bufname = string.format("octo://%s/review/%s/threads/%s%s:%d", repo, current_review.id, side, path, line)
  local existing_bufnr = vim.fn.bufnr(bufname)

  if existing_bufnr ~= -1 then
    if vim.api.nvim_buf_is_loaded(existing_bufnr) then
      return octo_buffers[existing_bufnr]
    end

    -- Weird situation, force delete buffer and start from scratch
    vim.api.nvim_buf_delete(existing_bufnr, { force = true })
  end

  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(bufnr, bufname)
  local buffer = OctoBuffer:new {
    bufnr = bufnr,
    number = number,
    repo = repo,
  }
  buffer:render_threads(threads)
  buffer:render_signs()
  vim.api.nvim_buf_call(bufnr, function()
    utils.clear_history()
  end)
  return buffer
end

return M
