return {
    "lewis6991/gitsigns.nvim",

    event = { "BufReadPre", "BufNewFile" },

    opts = {
        signs = {
            add          = { text = "│" },
            change       = { text = "│" },
            delete       = { text = "_" },
            topdelete    = { text = "‾" },
            changedelete = { text = "~" },
            untracked    = { text = "┆" },
        },

        current_line_blame = true,
    },

    config = function(_, opts)
        require("config.private").mask_gitsigns()
        require("gitsigns").setup(opts)
    end,

    keys = {
        { "]h", function() require("gitsigns").next_hunk() end, desc = "Next hunk" },
        { "[h", function() require("gitsigns").prev_hunk() end, desc = "Previous hunk" },

        { "<leader>hs", function() require("gitsigns").stage_hunk() end, desc = "Stage hunk" },
        { "<leader>hr", function() require("gitsigns").reset_hunk() end, desc = "Reset hunk" },
        { "<leader>hp", function() require("gitsigns").preview_hunk() end, desc = "Preview hunk" },

        { "<leader>hb", function() require("gitsigns").blame_line() end, desc = "Blame line" },
        { "<leader>hd", function() require("gitsigns").diffthis() end, desc = "Diff this" },
    },
}
