---Shows images inside of embeds through snacks.nvim and the kitty graphics protocol.
---Images are drawn with unicode placeholders. These are regular characters, so unlike
---snacks' own placements they also work in virtual lines.
---See https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders

---@class MarkdownEmbedPlacement
---@field id integer
---@field update fun(self: MarkdownEmbedPlacement)
---@field error fun(self: MarkdownEmbedPlacement)

---@class MarkdownEmbedGrid
---@field lines table[][]
---@field width integer

---@class MarkdownEmbedImage
---@field image table The image object of snacks.nvim
---@field tracker MarkdownEmbedPlacement
---@field ready boolean
---@field failed boolean
---@field grids table<string, MarkdownEmbedGrid>

---@class MarkdownEmbedImageMatch
---@field row integer Last buffer row of the image, zero-based
---@field src string

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)

---Combining characters that encode the row and column of a placeholder cell
---@type string[]
local DIACRITICS = vim.tbl_map(
    function(code)
        return vim.fn.nr2char(tonumber(code, 16))
    end,
    vim.split(
        "0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,"
            .. "035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,"
            .. "0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,"
            .. "05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,"
            .. "0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,"
            .. "06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,"
            .. "0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,"
            .. "081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,"
            .. "082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,"
            .. "1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,"
            .. "1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,"
            .. "1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,"
            .. "1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,"
            .. "20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,"
            .. "2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,"
            .. "2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,"
            .. "A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,"
            .. "AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,"
            .. "1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244",
        ",",
        { plain = true }
    )
)

---Snacks counts its placement ids up from a small number, so a high start avoids collisions.
---The id has to fit into 24 bits, because it is encoded as a color.
local next_placement_id = 0x800000

---@type table<string, MarkdownEmbedImage>
local entries = {}

---@type boolean?
local is_supported = nil
local is_detecting = false

---@type fun()
local on_change = function() end

local M = {}

---Returns the image module of snacks.nvim if it is installed and enabled.
---@return table?
local function get_snacks_image()
    local has_snacks, snacks = pcall(require, "snacks")
    if not has_snacks or type(snacks) ~= "table" then
        return nil
    end
    local has_image, image = pcall(function()
        return snacks.image
    end)
    if not has_image or type(image) ~= "table" or not image.config or image.config.enabled == false then
        return nil
    end
    return image
end

---Creates an object that snacks accepts as the placement of an image.
---@param on_update fun(placement: MarkdownEmbedPlacement)
---@param on_error fun()
---@return MarkdownEmbedPlacement
local function create_placement(on_update, on_error)
    local placement = { id = next_placement_id, update = on_update, error = on_error }
    next_placement_id = next_placement_id + 1
    return placement
end

---Registers a function that is called whenever more images can be displayed.
---@param callback fun()
function M.set_on_change(callback)
    if type(callback) ~= "function" then
        return
    end
    on_change = callback
end

---Checks whether the terminal supports unicode placeholders. The terminal is queried
---asynchronously, so this returns false until the answer has arrived.
---@return boolean
function M.is_supported()
    if is_supported ~= nil then
        return is_supported
    end
    local snacks_image = get_snacks_image()
    if not snacks_image then
        is_supported = false
        return false
    end

    if not is_detecting then
        is_detecting = true
        snacks_image.terminal.detect(function()
            is_supported = snacks_image.terminal.env().placeholders == true
            if is_supported then
                on_change()
            end
        end)
    end
    return is_supported == true
end

---Finds all images in a parsed markdown buffer. Relative paths are resolved by snacks
---based on the name of the buffer.
---@param buffer integer
---@return MarkdownEmbedImageMatch[]
function M.find(buffer)
    local matches = {} ---@type MarkdownEmbedImageMatch[]
    local snacks_image = get_snacks_image()
    if not snacks_image or not vim.api.nvim_buf_is_valid(buffer) then
        return matches
    end

    pcall(snacks_image.doc.find, buffer, function(found)
        for _, match in ipairs(found) do
            local is_note = type(match.src) == "string" and match.src:gsub("#.*$", ""):match("%.md$") ~= nil
            if match.src and match.range and match.type ~= "math" and not is_note then
                table.insert(matches, { row = match.range[3] - 1, src = match.src })
            end
        end
    end)
    table.sort(matches, function(left, right)
        return left.row < right.row
    end)
    return matches
end

---Loads an image and sends it to the terminal, or sends it again if snacks has dropped it
---in the meantime. The registered callback is called once a new image can be displayed.
---@param src string
function M.load(src)
    if type(src) ~= "string" or src == "" or not M.is_supported() then
        return
    end
    local snacks_image = get_snacks_image()
    if not snacks_image then
        return
    end

    local entry = entries[src]
    if entry then
        if entry.ready then
            entry.image:place(entry.tracker)
        end
        return
    end

    local created, image = pcall(snacks_image.image.new, src)
    if not created or not image then
        vim.notify_once("markdown-embed: could not load image: " .. tostring(image), vim.log.levels.WARN)
        return
    end

    entry = { image = image, ready = false, failed = false, grids = {} }
    entry.tracker = create_placement(function()
        if not entry.ready then
            entry.ready = true
            on_change()
        end
    end, function()
        entry.failed = true
    end)
    entries[src] = entry

    if image:failed() then
        entry.failed = true
        return
    end
    image:place(entry.tracker)
    if image.sent and not entry.ready then
        -- Snacks only reports images that are sent after they have been placed
        entry.ready = true
        on_change()
    end
end

---Returns the placeholder lines of an image, scaled down to the given number of cells.
---Returns nil if the image is not loaded.
---@param src string
---@param max_columns integer
---@param max_rows integer
---@return MarkdownEmbedGrid?
function M.get_grid(src, max_columns, max_rows)
    local entry = entries[src]
    local snacks_image = get_snacks_image()
    if not entry or not entry.ready or not snacks_image or max_columns < 1 or max_rows < 1 then
        return nil
    end

    local image = entry.image
    local limits = {
        width = math.min(max_columns, snacks_image.config.doc.max_width or max_columns, #DIACRITICS),
        height = math.min(max_rows, snacks_image.config.doc.max_height or max_rows, #DIACRITICS),
    }
    local has_size, size = pcall(snacks_image.util.fit, image.file, limits, { info = image.info })
    if not has_size then
        return nil
    end

    local key = size.width .. "x" .. size.height
    if entry.grids[key] then
        return entry.grids[key]
    end

    local placement = create_placement(function(placement)
        snacks_image.terminal.request({
            a = "p",
            U = 1,
            i = image.id,
            p = placement.id,
            C = 1,
            c = size.width,
            r = size.height,
        })
    end, function() end)
    image.placements[placement.id] = placement
    if image.sent then
        placement:update()
    end

    -- The terminal reads the image id from the foreground and the placement id from the underline color
    local highlight = "MarkdownEmbedImage" .. placement.id
    Snacks.util.set_hl({
        [highlight] = { fg = image.id, sp = placement.id, bg = "none", nocombine = true },
    })

    local lines = {} ---@type table[][]
    for row = 1, size.height do
        local cells = {} ---@type string[]
        for column = 1, size.width do
            table.insert(cells, PLACEHOLDER .. DIACRITICS[row] .. DIACRITICS[column])
        end
        table.insert(lines, { { table.concat(cells), highlight } })
    end

    entry.grids[key] = { lines = lines, width = size.width }
    return entry.grids[key]
end

---Removes all images from the memory of the terminal.
function M.clear()
    local snacks_image = get_snacks_image()
    if not snacks_image then
        return
    end
    for _, entry in pairs(entries) do
        if entry.image.sent then
            pcall(snacks_image.terminal.request, { a = "d", d = "I", i = entry.image.id })
        end
    end
    entries = {}
end

return M
