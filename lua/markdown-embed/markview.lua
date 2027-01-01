---Renders markdown through markview.nvim in a hidden scratch buffer and converts
---the resulting decorations into chunks that can be used as virtual lines.

---@alias MarkdownEmbedHighlight string|integer
---@alias MarkdownEmbedChunk { [1]: string, [2]: MarkdownEmbedHighlight[] }

---@class MarkdownEmbedCell
---@field text string
---@field width integer
---@field highlights MarkdownEmbedHighlight[]

---@class MarkdownEmbedSpan
---@field start_col integer
---@field end_col integer
---@field priority integer
---@field order integer
---@field highlight MarkdownEmbedHighlight?
---@field conceal string?

---@class MarkdownEmbedVirtualText
---@field col integer
---@field position string
---@field window_col integer?
---@field chunks table[]

---@class MarkdownEmbedRow
---@field hidden boolean
---@field line_highlights MarkdownEmbedHighlight[]
---@field spans MarkdownEmbedSpan[]
---@field virtual_texts MarkdownEmbedVirtualText[]
---@field lines_above table[][]
---@field lines_below table[][]

---@class MarkdownEmbedImageSlot
---@field after integer Number of the rendered line that the image follows
---@field src string

---@class MarkdownEmbedResult
---@field lines MarkdownEmbedChunk[][]
---@field widths integer[]
---@field images MarkdownEmbedImageSlot[]

local DEFAULT_PRIORITY = 4096
local MAX_CACHE_ENTRIES = 500

---Rendering is expensive and embeds are updated on every BufEnter, so results are
---reused as long as the content and the width stay the same.
---@type table<string, MarkdownEmbedResult>
local cache = {}
local cache_size = 0

local M = {}

---Normalizes a single highlight or a list of highlights to a list.
---@param highlight MarkdownEmbedHighlight|MarkdownEmbedHighlight[]|nil
---@return MarkdownEmbedHighlight[]
local function to_highlight_list(highlight)
    if highlight == nil or highlight == "" then
        return {}
    end
    if type(highlight) == "table" then
        return highlight
    end
    return { highlight }
end

---Splits text into cells, one per character, including composing characters.
---@param text string
---@param highlights MarkdownEmbedHighlight[]
---@return MarkdownEmbedCell[]
local function text_to_cells(text, highlights)
    local cells = {} ---@type MarkdownEmbedCell[]
    if text == "" then
        return cells
    end
    for _, character in ipairs(vim.fn.split(text, "\\zs")) do
        local rendered = character == "\t" and string.rep(" ", vim.o.tabstop) or character
        table.insert(cells, {
            text = rendered,
            width = vim.fn.strdisplaywidth(rendered),
            highlights = highlights,
        })
    end
    return cells
end

---Converts virtual text chunks to cells on top of the given base highlights.
---@param chunks table[]
---@param base_highlights MarkdownEmbedHighlight[]
---@return MarkdownEmbedCell[]
local function chunks_to_cells(chunks, base_highlights)
    local cells = {} ---@type MarkdownEmbedCell[]
    for _, chunk in ipairs(chunks) do
        local highlights = vim.list_extend(vim.list_extend({}, base_highlights), to_highlight_list(chunk[2]))
        vim.list_extend(cells, text_to_cells(chunk[1], highlights))
    end
    return cells
end

---Sums up the display width of all cells.
---@param cells MarkdownEmbedCell[]
---@return integer
local function cells_width(cells)
    local width = 0
    for _, cell in ipairs(cells) do
        width = width + cell.width
    end
    return width
end

---Merges neighboring cells with identical highlights to keep the chunk count low.
---@param cells MarkdownEmbedCell[]
---@return MarkdownEmbedChunk[]
local function cells_to_chunks(cells)
    local chunks = {} ---@type MarkdownEmbedChunk[]
    for _, cell in ipairs(cells) do
        local last = chunks[#chunks]
        if last and vim.deep_equal(last[2], cell.highlights) then
            last[1] = last[1] .. cell.text
        else
            table.insert(chunks, { cell.text, cell.highlights })
        end
    end
    return chunks
end

---Places cells on top of existing cells, starting at the given display column.
---@param cells MarkdownEmbedCell[]
---@param overlay MarkdownEmbedCell[]
---@param column integer
---@return MarkdownEmbedCell[]
local function overlay_cells(cells, overlay, column)
    local overlay_end = column + cells_width(overlay)
    local result = {} ---@type MarkdownEmbedCell[]
    local tail = {} ---@type MarkdownEmbedCell[]
    local position = 0

    for _, cell in ipairs(cells) do
        if position + cell.width <= column then
            table.insert(result, cell)
        elseif position >= overlay_end then
            table.insert(tail, cell)
        end
        position = position + cell.width
    end

    local missing = column - cells_width(result)
    if missing > 0 then
        table.insert(result, { text = string.rep(" ", missing), width = missing, highlights = {} })
    end

    vim.list_extend(result, overlay)
    return vim.list_extend(result, tail)
end

---Wraps cells at the given width and prefers breaking after spaces.
---The prefix is repeated on every continuation line, for example the border of a block quote.
---@param cells MarkdownEmbedCell[]
---@param width integer
---@param prefix MarkdownEmbedCell[]
---@return MarkdownEmbedCell[][]
local function wrap_cells(cells, width, prefix)
    local prefix_width = cells_width(prefix)
    if prefix_width > width / 3 then
        prefix, prefix_width = {}, 0
    end

    local lines = {} ---@type MarkdownEmbedCell[][]
    local current = {} ---@type MarkdownEmbedCell[]
    local current_width = 0

    for _, cell in ipairs(cells) do
        if current_width + cell.width > width and #current > 0 then
            local break_index = #current
            for index = #current, 1, -1 do
                if current[index].text == " " then
                    break_index = index
                    break
                end
            end
            -- Avoid breaking inside of the indentation, as this would leave an empty line
            if cells_width(vim.list_slice(current, 1, break_index)) < width / 3 then
                break_index = #current
            end
            table.insert(lines, vim.list_slice(current, 1, break_index))
            current = vim.list_extend(vim.list_slice(prefix), vim.list_slice(current, break_index + 1, #current))
            current_width = cells_width(current)
        end
        table.insert(current, cell)
        current_width = current_width + cell.width
    end

    table.insert(lines, current)
    return lines
end

---Creates an empty decoration record for every buffer line.
---@param count integer
---@return MarkdownEmbedRow[]
local function create_rows(count)
    local rows = {} ---@type MarkdownEmbedRow[]
    for _ = 1, count do
        table.insert(rows, {
            hidden = false,
            line_highlights = {},
            spans = {},
            virtual_texts = {},
            lines_above = {},
            lines_below = {},
        })
    end
    return rows
end

---Distributes a possibly multi-line highlight or conceal range over the affected rows.
---@param rows MarkdownEmbedRow[]
---@param range integer[]
---@param priority integer
---@param highlight MarkdownEmbedHighlight?
---@param conceal string?
local function add_span(rows, range, priority, highlight, conceal)
    local start_row, start_col, end_row, end_col = range[1], range[2], range[3], range[4]
    for row_index = start_row, math.min(end_row, #rows - 1) do
        local row = rows[row_index + 1]
        table.insert(row.spans, {
            start_col = row_index == start_row and start_col or 0,
            end_col = row_index == end_row and end_col or math.huge,
            priority = priority,
            order = #row.spans,
            highlight = highlight,
            conceal = conceal,
        })
    end
end

---Collects the highlights and conceals of all treesitter trees, including injections.
---@param buffer integer
---@param rows MarkdownEmbedRow[]
local function collect_treesitter(buffer, rows)
    local has_parser, parser = pcall(vim.treesitter.get_parser, buffer, "markdown")
    if not has_parser or not parser then
        return
    end

    parser:parse(true)
    parser:for_each_tree(function(tree, language_tree)
        local language = language_tree:lang()
        local has_query, query = pcall(vim.treesitter.query.get, language, "highlights")
        if not has_query or not query then
            return
        end

        for id, node, metadata in query:iter_captures(tree:root(), buffer, 0, -1) do
            local name = query.captures[id]
            local capture_metadata = metadata[id] or {}
            local range = { vim.treesitter.get_node_range(node) }
            if capture_metadata.range then
                local custom = capture_metadata.range
                range = #custom == 6 and { custom[1], custom[2], custom[4], custom[5] } or custom
            end

            local is_internal = vim.startswith(name, "_") or name == "spell" or name == "nospell"
            local highlight = nil ---@type string?
            if not is_internal and name ~= "conceal" then
                highlight = "@" .. name .. "." .. language
            end

            local priority = tonumber(metadata.priority or capture_metadata.priority) or vim.hl.priorities.treesitter
            add_span(rows, range, priority, highlight, metadata.conceal or capture_metadata.conceal)
        end
    end)
end

---Collects all decorations that markview has placed as extmarks.
---@param buffer integer
---@param rows MarkdownEmbedRow[]
local function collect_extmarks(buffer, rows)
    local extmarks = vim.api.nvim_buf_get_extmarks(buffer, -1, 0, -1, { details = true })
    for _, extmark in ipairs(extmarks) do
        local start_row, start_col, details = extmark[2], extmark[3], extmark[4] or {}
        local row = rows[start_row + 1]
        if not row then
            goto continue
        end

        local end_row = details.end_row or start_row
        local end_col = details.end_col or start_col
        local priority = details.priority or DEFAULT_PRIORITY

        if details.conceal_lines then
            for row_index = start_row, math.min(end_row, #rows - 1) do
                rows[row_index + 1].hidden = true
            end
        end

        if details.line_hl_group then
            for row_index = start_row, math.min(end_row, #rows - 1) do
                vim.list_extend(rows[row_index + 1].line_highlights, to_highlight_list(details.line_hl_group))
            end
        end

        if details.hl_group or details.conceal then
            for _, highlight in ipairs(to_highlight_list(details.hl_group)) do
                add_span(rows, { start_row, start_col, end_row, end_col }, priority, highlight, nil)
            end
            if details.conceal then
                add_span(rows, { start_row, start_col, end_row, end_col }, priority, nil, details.conceal)
            end
        end

        if details.virt_text then
            table.insert(row.virtual_texts, {
                col = start_col,
                position = details.virt_text_pos or "eol",
                window_col = details.virt_text_win_col,
                chunks = details.virt_text,
            })
        end

        if details.virt_lines then
            vim.list_extend(details.virt_lines_above and row.lines_above or row.lines_below, details.virt_lines)
        end

        ::continue::
    end
end

---Applies all decorations of a row to its text and returns the visible cells,
---followed by the cells that have to be repeated when the row is wrapped.
---@param text string
---@param row MarkdownEmbedRow
---@param width integer
---@return MarkdownEmbedCell[] cells
---@return MarkdownEmbedCell[] prefix
local function compose_row(text, row, width)
    table.sort(row.spans, function(left, right)
        if left.priority ~= right.priority then
            return left.priority < right.priority
        end
        return left.order < right.order
    end)

    local inline = {} ---@type table<integer, MarkdownEmbedCell[]>
    for _, virtual_text in ipairs(row.virtual_texts) do
        if virtual_text.position == "inline" then
            inline[virtual_text.col] = vim.list_extend(
                inline[virtual_text.col] or {},
                chunks_to_cells(virtual_text.chunks, row.line_highlights)
            )
        end
    end

    local cells = {} ---@type MarkdownEmbedCell[]
    local columns = {} ---@type table<integer, integer>
    local display_column = 0
    local active_conceal = nil ---@type MarkdownEmbedSpan?
    local byte_col = 0

    ---@param new_cells MarkdownEmbedCell[]
    local function append(new_cells)
        vim.list_extend(cells, new_cells)
        display_column = display_column + cells_width(new_cells)
    end

    for _, character in ipairs(text == "" and {} or vim.fn.split(text, "\\zs")) do
        append(inline[byte_col] or {})
        columns[byte_col] = display_column

        local highlights = vim.list_extend({}, row.line_highlights)
        local conceal = nil ---@type MarkdownEmbedSpan?
        for _, span in ipairs(row.spans) do
            if span.start_col <= byte_col and byte_col < span.end_col then
                if span.highlight then
                    table.insert(highlights, span.highlight)
                end
                if span.conceal then
                    conceal = span
                end
            end
        end

        if not conceal then
            append(text_to_cells(character, highlights))
        elseif conceal ~= active_conceal and conceal.conceal ~= "" then
            append(text_to_cells(conceal.conceal, highlights))
        end
        active_conceal = conceal
        byte_col = byte_col + #character
    end

    for col = byte_col, byte_col + 1 do
        append(inline[col] or {})
    end
    columns[byte_col] = display_column

    -- Line highlights span the whole width, just like in a regular window. This has to happen
    -- before placing overlays, so that the gap next to right-aligned text is highlighted as well.
    local eol_column = display_column + 1
    if #row.line_highlights > 0 and display_column < width then
        vim.list_extend(cells, text_to_cells(string.rep(" ", width - display_column), row.line_highlights))
    end

    for _, virtual_text in ipairs(row.virtual_texts) do
        if virtual_text.position ~= "inline" then
            local overlay = chunks_to_cells(virtual_text.chunks, row.line_highlights)
            local column = columns[virtual_text.col] or display_column
            if virtual_text.position == "right_align" then
                column = math.max(0, width - cells_width(overlay))
            elseif virtual_text.position == "eol" then
                column = eol_column
                eol_column = eol_column + cells_width(overlay) + 1
            elseif virtual_text.window_col then
                column = virtual_text.window_col
            end
            cells = overlay_cells(cells, overlay, column)
        end
    end

    local prefix = {} ---@type MarkdownEmbedCell[]
    local quote_marker = text:match("^[%s>]*>%s?")
    local prefix_width = quote_marker and columns[#quote_marker] or 0
    for _, cell in ipairs(cells) do
        if cells_width(prefix) + cell.width > prefix_width then
            break
        end
        table.insert(prefix, cell)
    end

    return cells, prefix
end

---Converts a decorated buffer to wrapped lines of cells and maps the images to these lines.
---@param buffer integer
---@param width integer
---@param images MarkdownEmbedImageMatch[]
---@return MarkdownEmbedCell[][] lines
---@return MarkdownEmbedImageSlot[] slots
local function flatten_buffer(buffer, width, images)
    local lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false)
    local rows = create_rows(#lines)
    collect_treesitter(buffer, rows)
    collect_extmarks(buffer, rows)

    local result = {} ---@type MarkdownEmbedCell[][]
    local slots = {} ---@type MarkdownEmbedImageSlot[]
    ---@param virtual_lines table[][]
    local function append_virtual_lines(virtual_lines)
        for _, virtual_line in ipairs(virtual_lines) do
            vim.list_extend(result, wrap_cells(chunks_to_cells(virtual_line, {}), width, {}))
        end
    end

    for index, text in ipairs(lines) do
        local row = rows[index]
        append_virtual_lines(row.lines_above)
        if not row.hidden then
            local cells, prefix = compose_row(text, row, width)
            vim.list_extend(result, wrap_cells(cells, width, prefix))
        end
        append_virtual_lines(row.lines_below)
        for _, image in ipairs(images) do
            if image.row == index - 1 then
                table.insert(slots, { after = #result, src = image.src })
            end
        end
    end
    return result, slots
end

---Renders markdown lines with markview and returns one list of chunks per visible line,
---together with the display width of each line. Returns nil if markview cannot be used.
---Images are only searched if a directory is given, which relative paths are resolved against.
---@param content string[]
---@param width integer
---@param image_directory string?
---@return MarkdownEmbedResult?
function M.render(content, width, image_directory)
    if type(content) ~= "table" or #content == 0 or type(width) ~= "number" or width < 1 then
        return nil
    end
    local has_markview, markview = pcall(require, "markview")
    if not has_markview or not markview.strict_render then
        return nil
    end

    local cache_key = width .. "\n" .. (image_directory or "") .. "\n" .. table.concat(content, "\n")
    if cache[cache_key] then
        return cache[cache_key]
    end

    local buffer = vim.api.nvim_create_buf(false, true)
    if buffer == 0 then
        return nil
    end

    local window = nil ---@type integer?
    local success, result, slots = pcall(function()
        vim.api.nvim_buf_set_lines(buffer, 0, -1, false, content)
        -- Autocommands are skipped so that no LSP, linter or preview attaches to the scratch buffer
        vim.api.nvim_buf_call(buffer, function()
            vim.cmd("noautocmd setlocal filetype=markdown")
            if image_directory then
                -- The file does not exist, but its directory is used to resolve image paths
                vim.cmd({
                    cmd = "file",
                    args = { ("%s/.markdown-embed-%d.md"):format(image_directory, buffer) },
                    magic = { file = false, bar = false },
                    mods = { noautocmd = true, keepalt = true, silent = true },
                })
            end
        end)

        -- markview measures the window of the buffer, for example for horizontal rules
        window = vim.api.nvim_open_win(buffer, false, {
            relative = "editor",
            row = 0,
            col = 0,
            width = width,
            height = 1,
            style = "minimal",
            border = "none",
            focusable = false,
            hide = true,
            noautocmd = true,
        })
        -- Wrapping is done while flattening, since virtual lines do not wrap on their own
        vim.api.nvim_set_option_value("wrap", false, { win = window })
        vim.api.nvim_set_option_value("signcolumn", "no", { win = window })

        markview.strict_render:render(buffer, math.huge, nil)
        local images = image_directory and require("markdown-embed.images").find(buffer) or {}
        return flatten_buffer(buffer, width, images)
    end)

    pcall(function()
        markview.strict_render:clear(buffer)
    end)
    if window and vim.api.nvim_win_is_valid(window) then
        vim.api.nvim_win_close(window, true)
    end
    if vim.api.nvim_buf_is_valid(buffer) then
        vim.api.nvim_buf_delete(buffer, { force = true })
    end

    if not success then
        vim.notify_once("markdown-embed: markview rendering failed: " .. tostring(result), vim.log.levels.WARN)
        return nil
    end

    local lines = {} ---@type MarkdownEmbedChunk[][]
    local widths = {} ---@type integer[]
    for _, cells in ipairs(result) do
        table.insert(lines, cells_to_chunks(cells))
        table.insert(widths, cells_width(cells))
    end

    if cache_size >= MAX_CACHE_ENTRIES then
        cache, cache_size = {}, 0
    end
    cache[cache_key] = { lines = lines, widths = widths, images = slots }
    cache_size = cache_size + 1
    return cache[cache_key]
end

return M
