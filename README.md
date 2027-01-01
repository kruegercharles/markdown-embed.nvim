# markdown-embed.nvim
This plugin allows you to embed whole markdown files or parts of them into other markdown files using virtual lines in Neovim.

![Screenshot](assets/screenshot.png)

This is my first Neovim plugin, so expect some rough edges.

# Motivation
I believe the [DRY (Don't Repeat Yourself)](https://en.wikipedia.org/wiki/Don't_repeat_yourself) principle is a fundamentally good principle to follow. But not just for code, but also for notes.

If you have written something once, don't waste your time writing it again and don't copy it over, but embed it. Therefore, if you have to change something, you only change it once and it is updated everywhere.

# Installation
Install via Lazy:
```lua
{
   "kruegercharles/markdown-embed.nvim",

   dependencies = {
        -- For file picking when embedding files
        "nvim-telescope/telescope.nvim",
        -- Optional, only needed for `use_markview`
        "OXY2DEV/markview.nvim",
        -- Optional, only needed for `render_images`
        "folke/snacks.nvim",
   },

   config = function()
        require("markdown-embed").setup({
            -- The plugin will look for files relative to this path
            -- It should also work independent of that with files in the same folder
            base_path = '/path/to/your/markdown/files',

            -- Render embeds with markview.nvim, so that they look like regular markdown files
            use_markview = true,

            -- Show images inside of embeds with snacks.nvim, requires `use_markview`
            render_images = true,

            -- Key mappings 
            mappings = {
                add_embed = "<Leader>ae",
                open_embed = "<Leader>oe",
            },
        })
    end
}
```

# Usage
## How to embed a file
I was inspired by the way Obsidian handles embeds, therefore the format for the embeds are: `![](path/to/file.md#heading)`

The text within `[...]` is ignored. Write whatever you want in there or leave it empty.

After the file path you can optionally specify a heading with `#heading`.
If you do not specify a heading, the whole file is embedded.
If you specify a heading, everything below that heading is embedded until a heading of the same or a higher level is encountered.

## Update embeds
To update the embeds, run the command `:UpdateEmbeds`. This will update all embeds in the current buffer.

Also, embeds are automatically updated when you open or save a markdown file or when you resize the window.

## Missing embeds
If an embedded file or heading cannot be found, the embed is reported as an error via `vim.diagnostic`. Therefore, it is shown according to your diagnostic configuration, and you can jump to it with e.g. `]d`.

# Rendering
By default, only headings, bold and italic text are highlighted in embeds. Both of the following options are disabled by default and require Neovim 0.11 or newer.

## Markdown
With `use_markview = true`, embeds are rendered by [markview.nvim](https://github.com/OXY2DEV/markview.nvim). Tables, code blocks, callouts, links, etc. then look the same as in a regular markdown file, and your markview configuration is used for embeds, too.

If markview.nvim is not installed, the default rendering is used.

## Images
With `render_images = true`, images inside of embeds are shown by [snacks.nvim](https://github.com/folke/snacks.nvim). This requires:
- `use_markview = true`
- The `image` module of snacks.nvim to be enabled
- A terminal that supports [unicode placeholders](https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders), e.g. Kitty or Ghostty

Image paths are resolved relative to the embedded file, and the `image.resolve`, `image.doc.max_width` and `image.doc.max_height` options of snacks.nvim are respected. Images are loaded as soon as their embed becomes visible.

# Known Limitations
- Other rendering plugins, like [render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim) or [image.nvim](https://github.com/3rd/image.nvim), do not work inside of embeds.
- Images are always shown below their line, even if they are surrounded by text.
- LaTeX formulas are not rendered as images inside of embeds.
- Embeds inside of embeds are not resolved.

If you know how to fix this, please open an issue and/or a pull request.

# Roadmap
- Render Latex in embeds
- Make plugin way more configurable
- Add health checks?

# Future Work
In theory, the logic of this plugin can be used to embed pretty much every type of text file within a markdown file.

For example, you could embed parts of a python file in a markdown file.

I currently don't have the need for that, but if that is something that interests you, feel free to fork my plugin and/or create a pull request.
