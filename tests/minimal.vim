" Parallel specs open the same CSV fixtures in separate Neovim processes.
set noswapfile
set rtp +=.
set rtp +=../plenary.nvim
runtime! plugin/plenary.vim
