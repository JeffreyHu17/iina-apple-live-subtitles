local mp = require 'mp'

local overlay = mp.create_osd_overlay('ass-events')
overlay.z = 20

local last_text = ''
local max_lines = 2
local last_final = true

local function get_number(name, fallback)
    local v = mp.get_property_number(name, fallback)
    if v == nil then return fallback end
    return v
end

local function get_bool(name, fallback)
    local v = mp.get_property_bool(name, fallback)
    if v == nil then return fallback end
    return v
end

local function get_string(name, fallback)
    local v = mp.get_property(name)
    if v == nil or v == '' then return fallback end
    return v
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function sanitize_font_name(value)
    value = tostring(value or 'sans-serif')
    value = value:gsub('[{}\\]', '')
    return value
end

local function escape_ass_text(text)
    local ok, escaped = pcall(mp.command_native, {'escape-ass', tostring(text or '')})
    if ok and type(escaped) == 'string' then return escaped end
    -- Conservative fallback if the bundled mpv is too old for escape-ass.
    local value = tostring(text or '')
    value = value:gsub('\\', '\\textbackslash')
    value = value:gsub('{', '\\{')
    value = value:gsub('}', '\\}')
    value = value:gsub('\r\n', '\n'):gsub('\r', '\n')
    value = value:gsub('\n', '\\N')
    return value
end

-- mpv color strings are #RRGGBB or #AARRGGBB. The leading alpha uses
-- conventional opacity (FF = opaque), while ASS alpha is inverted
-- (00 = opaque). Return an ASS BGR color and ASS alpha.
local function mpv_color_to_ass(value, fallback)
    local raw = tostring(value or fallback or '#FFFFFFFF'):gsub('%s+', '')
    local opacity = 1.0
    local r, g, b

    if raw:sub(1, 1) == '#' then
        local hex = raw:sub(2)
        if #hex == 8 and hex:match('^[0-9A-Fa-f]+$') then
            opacity = (tonumber(hex:sub(1, 2), 16) or 255) / 255
            r = tonumber(hex:sub(3, 4), 16)
            g = tonumber(hex:sub(5, 6), 16)
            b = tonumber(hex:sub(7, 8), 16)
        elseif #hex == 6 and hex:match('^[0-9A-Fa-f]+$') then
            r = tonumber(hex:sub(1, 2), 16)
            g = tonumber(hex:sub(3, 4), 16)
            b = tonumber(hex:sub(5, 6), 16)
        end
    else
        local parts = {}
        for item in raw:gmatch('[^/]+') do
            parts[#parts + 1] = tonumber(item)
        end
        local function byte(v)
            return math.floor(clamp(tonumber(v) or 0, 0, 1) * 255 + 0.5)
        end
        if #parts == 1 then
            r, g, b = byte(parts[1]), byte(parts[1]), byte(parts[1])
        elseif #parts == 2 then
            r, g, b = byte(parts[1]), byte(parts[1]), byte(parts[1])
            opacity = clamp(parts[2] or 1, 0, 1)
        elseif #parts >= 3 then
            r, g, b = byte(parts[1]), byte(parts[2]), byte(parts[3])
            if #parts >= 4 then opacity = clamp(parts[4] or 1, 0, 1) end
        end
    end

    if r == nil or g == nil or b == nil then
        r, g, b, opacity = 255, 255, 255, 1
    end
    local ass_alpha = math.floor((1 - opacity) * 255 + 0.5)
    return string.format('&H%02X%02X%02X&', b, g, r), string.format('&H%02X&', ass_alpha)
end

local function play_res()
    local d = mp.get_property_native('osd-dimensions') or {}
    local h = tonumber(d.h) or 720
    local w = tonumber(d.w) or 1280
    local aspect = tonumber(d.aspect)
    if not aspect or aspect <= 0 then
        local par = tonumber(d.par) or 1
        aspect = (w * par) / math.max(1, h)
    end

    local res_y = 720
    local res_x = math.max(1, math.floor(res_y * aspect + 0.5))
    return res_x, res_y, d
end

-- mpv's subtitle dimensions are expressed in 720p-scaled pixels. With an
-- ASS PlayResY of 720 the value is already correct when subtitles scale with
-- the window. Adjust only for the two alternative mpv scaling modes.
local function scaled_value(value, dims)
    value = tonumber(value) or 0
    local h = math.max(1, tonumber(dims.h) or 720)
    if not get_bool('sub-scale-by-window', true) then
        return value * 720 / h
    end
    if not get_bool('sub-scale-with-window', true) then
        local mt = tonumber(dims.mt) or 0
        local mb = tonumber(dims.mb) or 0
        local video_h = math.max(1, h - mt - mb)
        return value * video_h / h
    end
    return value
end

local function alignment_code(x, y)
    local column = x == 'left' and 1 or (x == 'right' and 3 or 2)
    if y == 'top' then return 6 + column end
    if y == 'center' then return 3 + column end
    return column
end

local function utf8_chars(s)
    local i, len = 1, #s
    return function()
        if i > len then return nil end
        local c = s:byte(i)
        local seqlen
        if c < 0x80 then seqlen = 1
        elseif c >= 0xF0 then seqlen = 4
        elseif c >= 0xE0 then seqlen = 3
        elseif c >= 0xC0 then seqlen = 2
        else seqlen = 1 end
        if i + seqlen - 1 > len then seqlen = 1 end
        local char = s:sub(i, i + seqlen - 1)
        local cp
        if seqlen == 1 then
            cp = c
        elseif seqlen == 2 then
            cp = ((c % 0x20) * 0x40) + (char:byte(2) % 0x40)
        elseif seqlen == 3 then
            cp = ((c % 0x10) * 0x1000) + ((char:byte(2) % 0x40) * 0x40) + (char:byte(3) % 0x40)
        else
            cp = ((c % 0x08) * 0x40000) + ((char:byte(2) % 0x40) * 0x1000) + ((char:byte(3) % 0x40) * 0x40) + (char:byte(4) % 0x40)
        end
        i = i + seqlen
        return char, cp
    end
end

-- libass only auto-wraps "native ASS" events on U+0020/\n (WrapStyle 0); the
-- Unicode-aware wrap_unicode feature that would break on CJK punctuation is
-- deliberately disabled for native ASS content. Since this overlay is a
-- native ASS event (mp.create_osd_overlay('ass-events')) and CJK speech
-- transcripts have no ASCII spaces, long CJK captions would otherwise run
-- off-screen uncropped. Wrap manually instead of relying on libass.
local FULLWIDTH_RANGES = {
    {0x1100, 0x115F}, {0x2E80, 0xA4CF}, {0xAC00, 0xD7A3},
    {0xF900, 0xFAFF}, {0xFF00, 0xFF60}, {0xFFE0, 0xFFE6},
    {0x20000, 0x3FFFD},
}

local function char_width(cp)
    for _, range in ipairs(FULLWIDTH_RANGES) do
        if cp >= range[1] and cp <= range[2] then return 1.0 end
    end
    return 0.55
end

local BREAK_AFTER = {
    [' ']=true, ['\t']=true,
    ['，']=true, ['。']=true, ['！']=true, ['？']=true, ['、']=true, ['；']=true, ['：']=true, ['…']=true,
    [',']=true, ['.']=true, ['!']=true, ['?']=true, [';']=true, [':']=true,
}

local function wrap_text(text, font_size, spacing, max_width, max_lines)
    if not text or text == '' or max_width == nil or max_width <= 0 or font_size <= 0 then
        return text
    end

    local lines, current = {}, {}
    local current_width = 0
    local break_at, break_width = nil, 0

    for ch, cp in utf8_chars(text) do
        if ch == '\n' then
            lines[#lines + 1] = table.concat(current)
            current, current_width = {}, 0
            break_at, break_width = nil, 0
        else
            local w = char_width(cp) * font_size + spacing
            if current_width + w > max_width and #current > 0 then
                if break_at then
                    local head, tail = {}, {}
                    for i = 1, break_at do head[#head + 1] = current[i] end
                    for i = break_at + 1, #current do tail[#tail + 1] = current[i] end
                    lines[#lines + 1] = table.concat(head)
                    current = tail
                    current_width = current_width - break_width
                else
                    lines[#lines + 1] = table.concat(current)
                    current, current_width = {}, 0
                end
                break_at, break_width = nil, 0
            end
            current[#current + 1] = ch
            current_width = current_width + w
            if BREAK_AFTER[ch] then
                break_at, break_width = #current, current_width
            end
        end
    end
    if #current > 0 then lines[#lines + 1] = table.concat(current) end

    if max_lines and #lines > max_lines then
        local dropped = #lines - max_lines
        local kept = {}
        for i = dropped + 1, #lines do kept[#kept + 1] = lines[i] end
        lines = kept
    end

    return table.concat(lines, '\n')
end

local function build_ass(text, is_final)
    local res_x, res_y, dims = play_res()

    local align_x = get_string('sub-align-x', 'center')
    local align_y = get_string('sub-align-y', 'bottom')
    local an = alignment_code(align_x, align_y)

    local margin_x = math.max(0, scaled_value(get_number('sub-margin-x', 19), dims))
    local margin_y = scaled_value(
        get_number('sub-margin-y', 34) + get_number('sub-margin-y-offset', 0),
        dims
    )

    local x
    if align_x == 'left' then
        x = margin_x
    elseif align_x == 'right' then
        x = res_x - margin_x
    else
        x = res_x / 2
    end

    local y
    if align_y == 'top' then
        y = margin_y
    elseif align_y == 'center' then
        y = res_y / 2
    else
        y = res_y - margin_y
    end

    -- Match mpv's documented sub-pos direction: 100 = original position,
    -- values below 100 move the subtitle up, values above 100 move it down.
    local sub_pos = clamp(get_number('sub-pos', 100), 0, 150)
    y = y + ((sub_pos - 100) / 100) * res_y
    y = clamp(y, -res_y * 0.5, res_y * 1.5)

    local font = sanitize_font_name(get_string('sub-font', 'sans-serif'))
    local font_size = scaled_value(
        get_number('sub-font-size', 38) * get_number('sub-scale', 1),
        dims
    )
    local spacing = scaled_value(get_number('sub-spacing', 0), dims)
    local outline = math.max(0, scaled_value(
        get_number('sub-border-size', get_number('sub-outline-size', 1.65)),
        dims
    ))
    local shadow = scaled_value(get_number('sub-shadow-offset', 0), dims)
    local blur = math.max(0, scaled_value(get_number('sub-blur', 0), dims))

    local primary, primary_alpha = mpv_color_to_ass(get_string('sub-color', '#FFFFFFFF'), '#FFFFFFFF')
    local outline_color, outline_alpha = mpv_color_to_ass(
        get_string('sub-border-color', get_string('sub-outline-color', '#FF000000')),
        '#FF000000'
    )
    local back_color, back_alpha = mpv_color_to_ass(
        get_string('sub-back-color', get_string('sub-shadow-color', '#00000000')),
        '#00000000'
    )

    local bold = get_bool('sub-bold', false) and 1 or 0
    local italic = get_bool('sub-italic', false) and 1 or 0

    -- \pos gives us deterministic placement while the remaining overrides
    -- mirror IINA/mpv's current plain-text subtitle style. Since this is an
    -- ASS OSD overlay, no temporary SRT or sub-reload is involved.
    local tags = string.format(
        '{\\an%d\\pos(%.2f,%.2f)\\fn%s\\fs%.2f\\fsp%.2f\\b%d\\i%d' ..
        '\\1c%s\\1a%s\\3c%s\\3a%s\\4c%s\\4a%s\\bord%.2f\\shad%.2f\\blur%.2f}',
        an, x, y, font, math.max(1, font_size), spacing, bold, italic,
        primary, primary_alpha, outline_color, outline_alpha,
        back_color, back_alpha, outline, shadow, blur
    )

    local available_width
    if align_x == 'left' then
        available_width = res_x - x - margin_x
    elseif align_x == 'right' then
        available_width = x - margin_x
    else
        available_width = 2 * math.min(x - margin_x, res_x - margin_x - x)
    end
    local wrapped = wrap_text(text, font_size, spacing, available_width, max_lines)

    overlay.res_x = res_x
    overlay.res_y = res_y
    return tags .. escape_ass_text(wrapped)
end

local function render()
    if last_text == '' then
        overlay.data = ''
        overlay:update()
        return
    end
    overlay.data = build_ass(last_text, last_final)
    overlay:update()
end

mp.register_script_message('als-caption', function(text, final_flag, lines)
    max_lines = clamp(tonumber(lines) or 2, 1, 3)
    last_text = tostring(text or '')
    last_final = tostring(final_flag or '0') == '1'
    render()
end)

mp.register_script_message('als-clear', function()
    last_text = ''
    last_final = true
    render()
end)

mp.register_script_message('als-remove', function()
    last_text = ''
    last_final = true
    overlay:remove()
end)

local watched = {
    'sub-font', 'sub-font-size', 'sub-scale', 'sub-scale-by-window', 'sub-scale-with-window',
    'sub-color', 'sub-border-color', 'sub-outline-color', 'sub-border-size', 'sub-outline-size',
    'sub-back-color', 'sub-shadow-color', 'sub-shadow-offset', 'sub-border-style', 'sub-blur',
    'sub-bold', 'sub-italic', 'sub-spacing', 'sub-margin-x', 'sub-margin-y', 'sub-margin-y-offset',
    'sub-pos', 'sub-align-x', 'sub-align-y', 'sub-justify', 'osd-dimensions'
}

for _, name in ipairs(watched) do
    mp.observe_property(name, 'native', function()
        if last_text ~= '' then render() end
    end)
end

mp.register_event('video-reconfig', function()
    if last_text ~= '' then render() end
end)

mp.msg.info('IINA Apple Live Subtitles ASS renderer loaded')
