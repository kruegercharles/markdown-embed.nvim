vim.api.nvim_set_hl(0, "EmbedMdContent", {
    fg = "gray",
})

vim.api.nvim_set_hl(0, "EmbedMdBold", {
    fg = "gray",
    bold = true,
})

vim.api.nvim_set_hl(0, "EmbedMdItalic", {
    fg = "gray",
    italic = true,
})

vim.api.nvim_set_hl(0, "EmbedMdBoldItalic", {
    fg = "gray",
    bold = true,
    italic = true,
})

---@class MarkdownEmbedMappings
---@field add_embed string?
---@field open_embed string?

---@class MarkdownEmbedConfig
---@field base_path string?
---@field mappings MarkdownEmbedMappings
---@field use_markview boolean
---@field render_images boolean Requires use_markview, snacks.nvim and a terminal with unicode placeholders

---@class MarkdownEmbedDisplayed
---@field extmark integer
---@field virtual_lines table[][]
---@field image_sources string[]

---@class MarkdownEmbedPending
---@field row integer
---@field virtual_lines table[][]
---@field image_sources string[]

---@type MarkdownEmbedConfig
local config = {
    base_path = nil,
    mappings = {
        add_embed = "<Leader>ae",
        open_embed = "<Leader>oe",
    },
    use_markview = false,
    render_images = false,
}

local namespace = vim.api.nvim_create_namespace("markdown-embed")
local diagnostic_namespace = vim.api.nvim_create_namespace("markdown-embed-diagnostics")

---Matches a whole embed, e.g. `![text](path/to/file.md#heading)`
local EMBED_PATTERN = "!%b[]%b()"

---The embeds that are currently displayed in each buffer
---@type table<integer, MarkdownEmbedDisplayed[]>
local displayed_embeds = {}

---Parses a line to extract the path and an optional heading.
---@param line string
---@return string? path
---@return string? heading
local function get_path_from_line(line)
    local full_link = line:match(EMBED_PATTERN)
    if not full_link then
        return nil, nil
    end

    local bracket_part = full_link:match("!%b[]")
    local link = full_link:sub(#bracket_part + 2, -2)

    -- Separate path and heading
    local path, heading = link:match("([^#]+)#?(.*)")
    if not path then
        path = link
    end

    -- Only process files that end with .md
    if not path:match("%.md$") then
        return nil, nil
    end

    if heading == "" then
        heading = nil
    end

    -- Decode URL-encoded spaces
    path = path:gsub("%%20", " ")
    if heading then
        heading = heading:gsub("%%20", " ")
    end

    return path, heading
end

---Returns the character and length of the fence if a line opens a fenced code block.
---The fence can directly follow a list marker, for example "- ```python".
---@param line string
---@return string? character
---@return integer? length
local function get_opening_fence(line)
    local text = line:gsub("^%s+", "")
    while text:match("^[-*+]%s+") or text:match("^%d+[.)]%s+") do
        text = text:gsub("^[-*+]%s+", ""):gsub("^%d+[.)]%s+", "")
    end

    local fence, info = text:match("^(```+)(.*)$")
    if fence and not info:find("`", 1, true) then
        return "`", #fence
    end
    fence = text:match("^~~~+")
    if fence then
        return "~", #fence
    end
    return nil, nil
end

---Finds all headings and returns their levels by line number. Lines in fenced code blocks
---are skipped, because comments often look like headings there.
---@param lines string[]
---@return table<integer, integer>
local function get_heading_levels(lines)
    local levels = {} ---@type table<integer, integer>
    local fence_character = nil ---@type string?
    local fence_length = 0

    for line_number, line in ipairs(lines) do
        if fence_character then
            local closing_fence = line:match("^%s*(" .. fence_character .. "+)%s*$")
            if closing_fence and #closing_fence >= fence_length then
                fence_character = nil
            end
        else
            local character, length = get_opening_fence(line)
            if character and length then
                fence_character, fence_length = character, length
            else
                local hashes = line:match("^ ? ? ?(#+)%s") or line:match("^ ? ? ?(#+)$")
                if hashes and #hashes <= 6 then
                    levels[line_number] = #hashes
                end
            end
        end
    end
    return levels
end

---Removes the differences between a heading in a file and the same heading in a link.
---@param text string
---@return string
local function normalize_heading(text)
    -- Links can contain regular spaces where the file contains non-breaking ones
    local normalized = text:gsub("\194\160", " ")
    -- Ignore ":", because that is how Obsidian handles it
    normalized = normalized:gsub(":", "")
    return vim.trim(normalized)
end

---Finds the line of a heading. A heading with exactly the given text is preferred over
---headings that only contain it. If there are several, the first one is used.
---@param lines string[]
---@param heading_levels table<integer, integer>
---@param heading string
---@return integer? line_number
local function find_heading(lines, heading_levels, heading)
    local target = normalize_heading(heading)
    if target == "" then
        return nil
    end

    local partial_match = nil ---@type integer?
    for line_number, line in ipairs(lines) do
        if heading_levels[line_number] then
            -- Headings can optionally be closed by hashes, for example "## Heading ##"
            local text = normalize_heading((line:gsub("^%s*#+", ""):gsub("%s+#+%s*$", "")))
            if text == target then
                return line_number
            end
            if not partial_match and text:find(target, 1, true) then
                partial_match = line_number
            end
        end
    end
    return partial_match
end

---Reads the content of a file given a path, optionally starting from a specific heading.
---@param path string
---@param heading string?
---@return string[]? content
---@return string? error
---@return string? resolved_path
local function read_file_content(path, heading)
    -- Just search in the current working directory first
    local resolved_path = path
    local file = io.open(path, "r")

    -- Search from current buffer's directory
    if not file then
        local current_file_dir = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":h")
        resolved_path = current_file_dir .. "/" .. path
        file = io.open(resolved_path, "r")
    end

    -- Try with base_path if it's configured
    if not file and config.base_path then
        resolved_path = vim.fn.findfile(path, config.base_path .. ";")
        file = io.open(resolved_path, "r")
    end

    if not file then
        return nil, "Embedded file not found: " .. path, nil
    end

    local file_lines = {}
    for file_line in file:lines() do
        table.insert(file_lines, file_line)
    end
    file:close()

    local content_to_embed = {}
    -- If no heading is specified, embed the entire file
    if not heading then
        content_to_embed = file_lines
    else
        -- Heading is specified, extract the section
        local heading_levels = get_heading_levels(file_lines)
        local heading_line = find_heading(file_lines, heading_levels, heading)
        if not heading_line then
            return nil, "Heading not found in " .. path .. ": " .. heading, nil
        end

        for line_number = heading_line + 1, #file_lines do
            local level = heading_levels[line_number]
            if level and level <= heading_levels[heading_line] then
                -- Stop if a heading of same or higher level is found
                break
            end
            table.insert(content_to_embed, file_lines[line_number])
        end
    end

    -- Remove trailing empty lines from the final content
    while #content_to_embed > 0 and content_to_embed[#content_to_embed]:match("^%s*$") do
        table.remove(content_to_embed)
    end

    return content_to_embed, nil, resolved_path
end

---Removes markdown formatting characters from text
---@param text string
---@return string
local function strip_markdown(text)
    -- Remove bold and italic markers
    text = text:gsub("%*%*(.-)%*%*", "%1")
    text = text:gsub("%*([^*].-[^*])%*", "%1")
    return text
end

---Wraps a single line of text to a given width (without markdown characters).
---@param text string
---@param width number
---@return string[]
local function wrap_text(text, width)
    if not text or #text == 0 then
        return { "" }
    end
    if width <= 0 then
        return { text }
    end

    local lines = {}
    local current_pos = 1
    while current_pos <= #text do
        -- Find the end of the chunk that fits within the width
        local end_pos = current_pos + width - 1
        if end_pos > #text then
            end_pos = #text
        end

        -- Adjust end_pos to avoid splitting multi-byte characters
        while end_pos < #text and text:byte(end_pos + 1) >= 0x80 and text:byte(end_pos + 1) < 0xc0 do
            end_pos = end_pos - 1
        end

        local sub = text:sub(current_pos, end_pos)
        -- Recalculate width for the substring and adjust if necessary
        while vim.fn.strdisplaywidth(sub) > width do
            end_pos = end_pos - 1
            -- Adjust again for multi-byte characters
            while text:byte(end_pos + 1) >= 0x80 and text:byte(end_pos + 1) < 0xc0 do
                end_pos = end_pos - 1
            end
            sub = text:sub(current_pos, end_pos)
        end

        table.insert(lines, sub)
        current_pos = end_pos + 1
    end
    return lines
end

---Parses a line for bold and italic markdown and returns chunks for virtual text.
---@param line string
---@param default_hl string
---@param bold_hl string
---@param italic_hl string
---@return table[] chunks Chunks in the format {text, highlight_group}
local function parse_line_for_highlights(line, default_hl, bold_hl, italic_hl)
    -- Check for headings first
    local heading_level, heading_text = line:match("^(#+)%s+(.*)")
    if heading_level and heading_text then
        -- It's a heading. The entire line should be bold.
        -- We parse the rest of the line for other highlights, but make them bold as well.
        local bold_italic_hl = "EmbedMdBoldItalic"
        return parse_line_for_highlights(heading_text, bold_hl, bold_hl, bold_italic_hl)
    end

    local chunks = {}
    local current_pos = 1
    while current_pos <= #line do
        -- Find the next bold or italic marker, whichever comes first
        local bold_s, _, bold_content = line:find("%*%*(.-)%*%*", current_pos)
        local italic_s, _, italic_content = line:find("%*([^*].-[^*])%*", current_pos)

        -- Determine which marker to process next
        local s, e, content, hl
        if bold_s and (not italic_s or bold_s < italic_s) then
            s, e, content = line:find("%*%*(.-)%*%*", current_pos)
            hl = bold_hl
        elseif italic_s then
            s, e, content = line:find("%*([^*].-[^*])%*", current_pos)
            hl = italic_hl
        else
            -- No more markers found, add the rest of the line
            local remaining = line:sub(current_pos)
            if #remaining > 0 then
                table.insert(chunks, { remaining, default_hl })
            end
            break
        end

        -- Add the part before the marker
        local prefix = line:sub(current_pos, s - 1)
        if #prefix > 0 then
            table.insert(chunks, { prefix, default_hl })
        end

        -- Add the highlighted content
        table.insert(chunks, { content, hl })

        -- Update current position to continue searching after the marker
        current_pos = e + 1
    end

    -- If the line was empty or had no content, return a single empty chunk
    if #chunks == 0 then
        return { { "", default_hl } }
    end

    return chunks
end

---Creates the virtual lines for the extmark with a border.
---@param content string[]?
---@param indent string
---@param highlight_group string
---@return table[][] virtual_lines
local function create_virtual_lines(content, indent, highlight_group)
    if not content or #content == 0 then
        return {
            { { indent .. "┌" .. string.rep("─", 2) .. "┐", highlight_group } },
            { { indent .. "│" .. string.rep(" ", 2) .. "│", highlight_group } },
            { { indent .. "└" .. string.rep("─", 2) .. "┘", highlight_group } },
        }
    end

    local window_width = vim.api.nvim_win_get_width(0)
    local max_embed_width = math.floor(window_width * 0.8)

    -- Calculate max width based on stripped markdown
    local max_line_width = 0
    for _, line in ipairs(content) do
        local stripped = strip_markdown(line)
        if vim.fn.strdisplaywidth(stripped) > max_line_width then
            max_line_width = vim.fn.strdisplaywidth(stripped)
        end
    end

    local display_width = math.min(max_line_width, max_embed_width)

    -- Process lines: parse highlights first, then wrap if needed
    local processed_lines = {}
    for _, line in ipairs(content) do
        local stripped = strip_markdown(line)
        local line_width = vim.fn.strdisplaywidth(stripped)

        if line_width > display_width then
            -- Need to wrap this line
            local wrapped_lines = wrap_text(stripped, display_width)
            for _, wrapped_line in ipairs(wrapped_lines) do
                table.insert(processed_lines, wrapped_line)
            end
        else
            -- Line fits, keep original for markdown parsing
            table.insert(processed_lines, line)
        end
    end

    local virtual_lines = {}
    -- Top border
    table.insert(
        virtual_lines,
        { { indent .. "┌" .. string.rep("─", display_width + 2) .. "┐", highlight_group } }
    )

    -- Content lines with side borders
    for _, line in ipairs(processed_lines) do
        local line_chunks = parse_line_for_highlights(line, highlight_group, "EmbedMdBold", "EmbedMdItalic")

        -- Calculate actual display width after stripping markdown
        local actual_width = 0
        for _, chunk in ipairs(line_chunks) do
            actual_width = actual_width + vim.fn.strdisplaywidth(chunk[1])
        end

        local padding = string.rep(" ", display_width - actual_width)

        -- Prepend the border and indent to the first chunk
        line_chunks[1][1] = indent .. "│ " .. line_chunks[1][1]
        -- Append the padding and border to the last chunk
        line_chunks[#line_chunks][1] = line_chunks[#line_chunks][1] .. padding .. " │"

        table.insert(virtual_lines, line_chunks)
    end

    -- Bottom border
    table.insert(
        virtual_lines,
        { { indent .. "└" .. string.rep("─", display_width + 2) .. "┘", highlight_group } }
    )

    return virtual_lines
end

---Adds all images that are already loaded below the lines they belong to.
---The result of the renderer is cached, therefore it is copied instead of modified.
---@param result MarkdownEmbedResult
---@param max_width integer
---@return table[][] lines
---@return integer[] widths
---@return string[] image_sources
local function insert_images(result, max_width)
    if #result.images == 0 then
        return result.lines, result.widths, {}
    end

    local images = require("markdown-embed.images")
    local max_height = vim.api.nvim_win_get_height(0)
    local lines, widths, image_sources = {}, {}, {}
    local next_image = 1
    for index, line in ipairs(result.lines) do
        table.insert(lines, line)
        table.insert(widths, result.widths[index])
        while result.images[next_image] and result.images[next_image].after <= index do
            local src = result.images[next_image].src
            table.insert(image_sources, src)
            local grid = images.get_grid(src, max_width, max_height)
            for _, grid_line in ipairs(grid and grid.lines or {}) do
                table.insert(lines, grid_line)
                table.insert(widths, grid.width)
            end
            next_image = next_image + 1
        end
    end
    return lines, widths, image_sources
end

---Creates the bordered virtual lines from content that is rendered by markview.
---Returns nil if markview is not available, so that the caller can fall back.
---@param content string[]?
---@param indent string
---@param border_hl string
---@param image_directory string?
---@return table[][]? virtual_lines
---@return string[] image_sources
local function create_markview_lines(content, indent, border_hl, image_directory)
    if not content or #content == 0 then
        return nil, {}
    end

    local max_width = math.floor(vim.api.nvim_win_get_width(0) * 0.8)
    local result = require("markdown-embed.markview").render(content, max_width, image_directory)
    if not result then
        return nil, {}
    end
    local lines, widths, image_sources = insert_images(result, max_width)

    local display_width = 0
    for _, width in ipairs(widths) do
        display_width = math.max(display_width, width)
    end

    local border = string.rep("─", display_width + 2)
    local virtual_lines = { { { indent .. "┌" .. border .. "┐", border_hl } } }
    for index, chunks in ipairs(lines) do
        local padding = string.rep(" ", display_width - widths[index])
        local virtual_line = { { indent .. "│ ", border_hl } }
        vim.list_extend(virtual_line, chunks)
        table.insert(virtual_line, { padding .. " │", border_hl })
        table.insert(virtual_lines, virtual_line)
    end
    table.insert(virtual_lines, { { indent .. "└" .. border .. "┘", border_hl } })

    return virtual_lines, image_sources
end

---Runs a function after a short delay and merges all calls that happen in the meantime.
---@param callback fun()
---@param delay_ms integer
---@return fun()
local function debounce(callback, delay_ms)
    local is_scheduled = false
    return function()
        if is_scheduled then
            return
        end
        is_scheduled = true
        vim.defer_fn(function()
            is_scheduled = false
            callback()
        end, delay_ms)
    end
end

---Loads the images of all embeds that are visible in a window of the current tab page.
local load_visible_images = debounce(function()
    local images = require("markdown-embed.images")
    for _, window in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local bufnr = vim.api.nvim_win_get_buf(window)
        local first, last = vim.fn.line("w0", window) - 1, vim.fn.line("w$", window)
        for _, embed in ipairs(displayed_embeds[bufnr] or {}) do
            local position = vim.api.nvim_buf_get_extmark_by_id(bufnr, namespace, embed.extmark, {})
            -- The virtual lines of the line above the window can still be visible
            if position[1] and position[1] >= first - 1 and position[1] <= last then
                for _, src in ipairs(embed.image_sources) do
                    images.load(src)
                end
            end
        end
    end
end, 50)

---Checks whether exactly the given embeds are already displayed in a buffer.
---@param bufnr integer
---@param embeds MarkdownEmbedPending[]
---@return boolean
local function is_up_to_date(bufnr, embeds)
    local displayed = displayed_embeds[bufnr] or {}
    if #displayed ~= #embeds then
        return false
    end
    for index, embed in ipairs(embeds) do
        local current = displayed[index]
        local position = vim.api.nvim_buf_get_extmark_by_id(bufnr, namespace, current.extmark, {})
        if
            position[1] ~= embed.row
            or not vim.deep_equal(current.image_sources, embed.image_sources)
            or not vim.deep_equal(current.virtual_lines, embed.virtual_lines)
        then
            return false
        end
    end
    return true
end

---Replaces all embeds of a buffer. Nothing is changed if they are already displayed, because
---new virtual lines can move the view if the window starts inside of an embed.
---@param bufnr integer
---@param embeds MarkdownEmbedPending[]
local function display_embeds(bufnr, embeds)
    if is_up_to_date(bufnr, embeds) then
        return
    end

    vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
    local displayed = {} ---@type MarkdownEmbedDisplayed[]
    for _, embed in ipairs(embeds) do
        table.insert(displayed, {
            extmark = vim.api.nvim_buf_set_extmark(bufnr, namespace, embed.row, 0, {
                virt_lines = embed.virtual_lines,
            }),
            virtual_lines = embed.virtual_lines,
            image_sources = embed.image_sources,
        })
    end
    displayed_embeds[bufnr] = displayed
end

---Creates an error diagnostic that covers the embed in the given line.
---@param row integer
---@param line string
---@param message string
---@return vim.Diagnostic.Set
local function create_diagnostic(row, line, message)
    local first, last = line:find(EMBED_PATTERN)
    return {
        lnum = row,
        col = first and first - 1 or 0,
        end_lnum = row,
        end_col = last or #line,
        severity = vim.diagnostic.severity.ERROR,
        source = "markdown-embed",
        message = message,
    }
end

---Main function to update embedded Markdown content.
---Embeds that cannot be found are reported as diagnostics.
local function update_embeds()
    local bufnr = vim.api.nvim_get_current_buf()
    local embeds = {} ---@type MarkdownEmbedPending[]
    local diagnostics = {} ---@type vim.Diagnostic.Set[]
    local render_images = config.use_markview
        and config.render_images
        and require("markdown-embed.images").is_supported()

    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local indent = "  "

    for i, line in ipairs(lines) do
        local path, heading = get_path_from_line(line)
        if path then
            local content, err, resolved_path = read_file_content(path, heading)
            if not content then
                table.insert(diagnostics, create_diagnostic(i - 1, line, err or "Embed not found: " .. path))
            else
                if heading then
                    -- Prepend the heading to the content to be displayed
                    table.insert(content, 1, "# " .. heading)
                end
                local embedded_lines
                local image_sources = {} ---@type string[]
                if config.use_markview then
                    local image_directory = render_images
                            and resolved_path
                            and vim.fn.fnamemodify(resolved_path, ":p:h")
                        or nil
                    embedded_lines, image_sources =
                        create_markview_lines(content, indent, "EmbedMdContent", image_directory)
                end
                embedded_lines = embedded_lines or create_virtual_lines(content, indent, "EmbedMdContent")
                -- Add empty virtual line above the content
                table.insert(embedded_lines, 1, { { "" } })
                -- Add empty virtual line below the content
                table.insert(embedded_lines, { { "" } })

                table.insert(embeds, { row = i - 1, virtual_lines = embedded_lines, image_sources = image_sources })
            end
        end
    end

    display_embeds(bufnr, embeds)
    vim.diagnostic.set(diagnostic_namespace, bufnr, diagnostics)
    if render_images then
        load_visible_images()
    end
end

---Updates the embeds of all visible markdown buffers.
local refresh_visible_embeds = debounce(function()
    local refreshed = {} ---@type table<integer, boolean>
    local windows = vim.api.nvim_tabpage_list_wins(0)
    table.insert(windows, 1, vim.api.nvim_get_current_win())
    for _, window in ipairs(windows) do
        local bufnr = vim.api.nvim_win_get_buf(window)
        if not refreshed[bufnr] and vim.api.nvim_buf_get_name(bufnr):match("%.md$") then
            refreshed[bufnr] = true
            vim.api.nvim_win_call(window, update_embeds)
        end
    end
end, 50)

---@param str string?
---@return string?
local function urlencode(str)
    if not str then
        return nil
    end
    str = str:gsub(" ", "%%20")
    return str
end

---@param str string?
---@return string?
local function urldecode(str)
    if not str then
        return nil
    end
    str = str:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
    return str
end

---Opens an embedded file and optionally jumps to a heading.
local function open_embedded_file()
    local bufnr = vim.api.nvim_get_current_buf()
    local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
    local line_content = vim.api.nvim_buf_get_lines(bufnr, cursor_line - 1, cursor_line, false)[1]

    local path, heading = get_path_from_line(line_content)

    if not path then
        vim.notify("No embed link found on the current line.", vim.log.levels.WARN)
        return
    end

    -- Resolve the file path
    local resolved_path = nil
    -- 1. Try current directory
    if vim.fn.filereadable(path) == 1 then
        resolved_path = path
    else
        -- 2. Try path relative to current buffer's directory
        local current_file_dir = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":h")
        local relative_path = current_file_dir .. "/" .. path
        if vim.fn.filereadable(relative_path) == 1 then
            resolved_path = relative_path
        else
            -- 3. Try with base_path if configured
            if config.base_path then
                local full_path = vim.fn.findfile(path, config.base_path .. ";")
                if full_path ~= "" then
                    resolved_path = full_path
                end
            end
        end
    end

    if not resolved_path then
        vim.notify("Embedded file not found: " .. path, vim.log.levels.ERROR)
        return
    end

    -- Open the file in a new buffer
    vim.cmd("edit " .. resolved_path)

    if heading then
        -- Schedule the jump to the heading after the file is opened
        vim.schedule(function()
            local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
            local heading_line = find_heading(lines, get_heading_levels(lines), urldecode(heading) or heading)
            if not heading_line then
                vim.notify("Heading not found: " .. heading, vim.log.levels.WARN)
                return
            end
            vim.api.nvim_win_set_cursor(0, { heading_line, 0 })
        end)
    end
end

---Picks a file and optionally a heading to embed.
local function pick_file_and_heading()
    local actions = require("telescope.actions")
    local action_state = require("telescope.actions.state")

    local function show_heading_picker(prompt_bufnr)
        actions.close(prompt_bufnr)
        local selection = action_state.get_selected_entry()
        local file_path = selection.path

        -- Read the selected file
        local file = io.open(file_path, "r")
        if not file then
            vim.notify("Error: Could not read file " .. file_path, vim.log.levels.ERROR)
            return
        end

        local lines = {}
        for line in file:lines() do
            table.insert(lines, line)
        end
        file:close()

        -- Extract headings
        local headings = {}
        local heading_levels = get_heading_levels(lines)
        for line_number, line in ipairs(lines) do
            if heading_levels[line_number] then
                table.insert(headings, line)
            end
        end

        -- Show heading picker
        require("telescope.pickers")
            .new({}, {
                prompt_title = "Select a Heading",
                finder = require("telescope.finders").new_table({
                    results = headings,
                    entry_maker = function(entry)
                        return {
                            value = entry,
                            display = entry,
                            ordinal = entry,
                        }
                    end,
                }),
                sorter = require("telescope.sorters").get_generic_fuzzy_sorter(),
                attach_mappings = function(prompt_bufnr, _)
                    actions.select_default:replace(function()
                        actions.close(prompt_bufnr)
                        local selection = action_state.get_selected_entry()
                        local heading_text = selection.value:match("^#+ (.*)")
                        local relative_path = vim.fn.fnamemodify(file_path, ":.")
                        local embed_link = string.format(
                            "![%s](%s#%s)",
                            heading_text,
                            urlencode(relative_path),
                            urlencode(heading_text)
                        )
                        vim.api.nvim_put({ embed_link }, "c", true, true)
                        update_embeds()
                    end)
                    return true
                end,
            })
            :find()
    end

    local find_files_opts = {
        attach_mappings = function(prompt_bufnr, map)
            -- Map '#' to open heading picker
            map("i", "#", function()
                show_heading_picker(prompt_bufnr)
            end)

            actions.select_default:replace(function()
                actions.close(prompt_bufnr)
                local selection = action_state.get_selected_entry()
                local file_path = selection.path
                local relative_path = vim.fn.fnamemodify(file_path, ":.")
                local file_name = vim.fn.fnamemodify(file_path, ":t:r")
                local embed_link = string.format("![%s](%s)", file_name, urlencode(relative_path))
                vim.api.nvim_put({ embed_link }, "c", true, true)
                update_embeds()
            end)
            return true
        end,
    }

    require("telescope.builtin").find_files(find_files_opts)
end

---@param opts MarkdownEmbedConfig?
local function setup(opts)
    config = vim.tbl_deep_extend("force", config, opts or {})

    -- Create a user command to trigger the update manually
    vim.api.nvim_create_user_command("UpdateEmbeds", update_embeds, {})
    vim.api.nvim_create_user_command("MarkdownAddEmbed", pick_file_and_heading, {})
    vim.api.nvim_create_user_command("MarkdownOpenEmbed", open_embedded_file, {})

    if config.mappings.add_embed then
        vim.keymap.set("n", config.mappings.add_embed, pick_file_and_heading, {
            desc = "Add embed",
        })
    end

    if config.mappings.open_embed then
        vim.keymap.set("n", config.mappings.open_embed, open_embedded_file, {
            desc = "Open embedded file",
        })
    end

    -- Create an augroup for managing autocommands
    local augroup = vim.api.nvim_create_augroup("EmbedMd", {
        clear = true,
    })

    -- Set up autocommand to run update_embeds on file open and write for .md files
    vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost" }, {
        group = augroup,
        pattern = "*.md",
        callback = update_embeds,
    })

    -- Set up autocommand to run update_embeds on window resize
    vim.api.nvim_create_autocmd("VimResized", {
        group = augroup,
        callback = update_embeds,
    })

    vim.api.nvim_create_autocmd("BufWipeout", {
        group = augroup,
        callback = function(event)
            displayed_embeds[event.buf] = nil
        end,
    })

    if config.render_images then
        local images = require("markdown-embed.images")
        images.set_on_change(refresh_visible_embeds)

        vim.api.nvim_create_autocmd("WinScrolled", {
            group = augroup,
            callback = load_visible_images,
        })
        vim.api.nvim_create_autocmd("VimLeavePre", {
            group = augroup,
            callback = images.clear,
        })
    end
end

return {
    setup = setup,
    update_embeds = update_embeds,
    open_embedded_file = open_embedded_file,
    add_embed = pick_file_and_heading,
    open_embed = open_embedded_file,
}
