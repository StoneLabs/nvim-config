vim.api.nvim_create_autocmd("FileType", {
  pattern = {
    "vue",
    "typescript",
    "tsx",
    "javascript",
    "javascriptreact",
    "typescriptreact",
    "html",
    "css",
    "json",
    "jsonc",
  },
  callback = function(ev)
    pcall(vim.treesitter.start, ev.buf)
  end,
})
