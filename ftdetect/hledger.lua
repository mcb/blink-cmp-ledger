-- Neovim already maps *.ledger and *.journal to "ledger"; hledger's own
-- extension is not covered. Both flavours share the same filetype.
vim.filetype.add({ extension = { hledger = "ledger" } })
