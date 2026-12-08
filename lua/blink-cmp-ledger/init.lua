-- blink.cmp source for ledger and hledger journals.
--
-- Picks the refresh backend for the running Neovim: vim.async on 0.13+, plain
-- callbacks on 0.12. To force one, use the module "blink-cmp-ledger.async" or
-- "blink-cmp-ledger.callbacks" directly in the provider config.
if vim.async then return require("blink-cmp-ledger.async") end
return require("blink-cmp-ledger.callbacks")
