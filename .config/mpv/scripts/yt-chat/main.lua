local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local options = {
    yt_dlp = 'yt-dlp', font_size = 11, max_lines = 0,
    image_overlay = true, python = 'python3', text_font = '', emoji_font = '', arabic_font = '',
}
require('mp.options').read_options(options, 'youtube-chat')
options.font_size = math.max(8, math.min(72, options.font_size))
options.max_lines = math.max(0, math.floor(options.max_lines))

local top, bottom = 18, 18
local row_pitch = math.ceil(options.font_size * 1.25)
local message_gap = math.max(1, math.ceil(options.font_size * 0.4))
local row_limit = math.floor((720 - top - bottom + message_gap) / (row_pitch + message_gap))
if options.max_lines > 0 then row_limit = math.min(row_limit, options.max_lines) end

local function pixels(n, h) return math.floor(n * h / 720 + 0.5) end

local overlay = mp.create_osd_overlay('ass-events')
local script_dir = utils.split_path(debug.getinfo(1, 'S').source:sub(2))
local helper = script_dir .. 'youtube-chat-render.py'
local bitmap_failed = false
local session

local function youtube_url(path)
    local url = (path or ''):gsub('^ytdl://', '')
    local host, route = url:match('^https?://([^/?#]+)(/[^#]*)')
    if not host then return end
    host = host:lower()
    if host == 'youtu.be' then
        if route:match('^/[%w_%-]+') then return url end
    elseif host == 'youtube.com' or host:match('%.youtube%.com$') then
        if (route:match('^/watch%?') and route:match('[?&]v=[%w_%-]+'))
            or route:match('^/live/[%w_%-]+') or route:match('^/shorts/[%w_%-]+')
            or route:match('^/embed/[%w_%-]+') then
            return url
        end
    end
end

local function local_sidecar(path)
    if not path then return end
    if path:sub(1, 7) == 'file://' then
        path = path:sub(8):gsub('^localhost/', '/')
        if path:sub(1, 1) ~= '/' then return end
        path = path:gsub('%%(%x%x)', function(byte) return string.char(tonumber(byte, 16)) end)
        if package.config:sub(1, 1) == '\\' then path = path:gsub('^/(%a:/)', '%1') end
    elseif path:match('^[%a][%w+%.%-]*://') then
        return
    end
    local media = utils.file_info(path)
    if not media or not media.is_file then return end
    local dir, name = utils.split_path(path)
    local stem = name:match('^(.+)%.[^.]+$') or name
    local filename = dir .. stem .. '.live_chat.json'
    local info = utils.file_info(filename)
    if info and info.is_file then return filename end
end

local function escape_ass(text)
    -- Keep viewer text from introducing ASS overrides, escapes, or events.
    return (text:gsub('\\', '\\\239\187\191'):gsub('{', '\\{'))
end

local function chat_text(value)
    if not value then return '' end
    if value.simpleText then return value.simpleText end
    local parts = {}
    for _, run in ipairs(value.runs or {}) do
        local emoji = run.emoji
        if emoji then
            local id = emoji.emojiId
            -- Unicode emoji IDs are the glyph sequence itself. Custom IDs are opaque.
            if not emoji.isCustomEmoji and type(id) == 'string' and id:find('[\128-\255]') then
                parts[#parts + 1] = id
            else
                parts[#parts + 1] = (emoji.shortcuts or {})[1] or run.text or ''
            end
        else
            parts[#parts + 1] = run.text or ''
        end
    end
    return table.concat(parts)
end

local function author_photo(value)
    local best, largest = nil, -1
    for _, thumbnail in ipairs(value and value.thumbnails or {}) do
        local url = thumbnail.url
        local host = type(url) == 'string' and url:match('^https://([^/]+)/')
        if host and (host == 'yt3.ggpht.com' or host == 'yt4.ggpht.com' or host == 'yt3.googleusercontent.com'
            or host:match('^lh[3-6]%.googleusercontent%.com$')) then
            local width = tonumber(thumbnail.width) or 0
            if width > largest then best, largest = url, width end
        end
    end
    return best
end

local function read_action(s, line, now)
    local action = utils.parse_json(line)
    local replay = action and action.replayChatItemAction
    if not replay then return end
    -- Online live chat uses arrival time. Local logs always use stored offsets.
    local live = not s.local_chat and action.isLive == true
    local offset = not live and tonumber(replay.videoOffsetTimeMsec or action.videoOffsetTimeMsec)
    if not live and not offset then return end
    local t = live and now or offset / 1000
    s.live = live
    local rows = s.rows
    for _, entry in ipairs(replay.actions or {}) do
        local item = entry.addChatItemAction and entry.addChatItemAction.item
        local paid = item and item.liveChatPaidMessageRenderer
        local renderer = item and (item.liveChatTextMessageRenderer or paid or item.liveChatMembershipItemRenderer)
        if renderer then
            local text = chat_text(renderer.message or renderer.headerSubtext)
            if text ~= '' then
                local amount = paid and chat_text(paid.purchaseAmountText) or ''
                if amount ~= '' then text = amount .. ' · ' .. text end
                local author = chat_text(renderer.authorName):gsub('^@', '')
                local n = #rows
                if n > 0 and t < rows[n].t then s.unsorted = true end
                -- YouTube stores colors as packed ARGB integers. Use an opaque RGB outline.
                local border = paid and ('#%06X'):format((tonumber(paid.headerBackgroundColor) or 0xffc107) % 0x1000000)
                rows[n + 1] = { t = t, order = n + 1, photo_url = author_photo(renderer.authorPhoto), border = border,
                    text = text:gsub('[%z\1-\31\127]', ' '), author = author:gsub('[%z\1-\31\127]', ' ') }
            end
        end
    end
end

local function poll_file(s, now)
    local file = io.open(s.filename, 'rb')
    if not file then
        if s.done then s.input_done = true end
        return
    end
    file:seek('set', s.offset)
    -- Bound the work per tick even if yt-dlp has downloaded a large replay.
    local chunk = file:read(128 * 1024)
    file:close()
    if not chunk then
        if s.done then
            if s.partial ~= '' then read_action(s, s.partial, now) end
            s.partial, s.input_done = '', true
        end
        return
    end
    s.offset = s.offset + #chunk
    local data = s.partial .. chunk
    local start = 1
    while true do
        local eol = data:find('\n', start, true)
        if not eol then break end
        read_action(s, data:sub(start, eol - 1), now)
        start = eol + 1
    end
    s.partial = data:sub(start)
end

local function last_at_or_before(rows, t)
    local lo, hi = 1, #rows
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if rows[mid].t <= t then lo = mid + 1 else hi = mid - 1 end
    end
    return hi
end

local function clear_bitmap(s)
    s.bitmap_wanted, s.bitmap_rendered = nil, nil
    if s.bitmap_visible then
        mp.commandv('overlay-remove', 0)
        s.bitmap_visible = false
    end
end

local function bitmap_error(s, detail)
    bitmap_failed = true
    clear_bitmap(s)
    msg.warn('Using text chat overlay: ' .. (detail or 'image renderer failed'))
end

local function photo_path(s, url)
    if not url then return end
    local photo = s.photos[url]
    if photo then return photo.path end
    if s.photo_jobs >= 4 then return end
    s.photo_serial = s.photo_serial + 1
    local path = s.base .. '.avatar-' .. s.photo_serial .. '.png'
    photo = {}
    s.photos[url] = photo
    s.photo_jobs = s.photo_jobs + 1
    photo.job = mp.command_native_async({ name = 'subprocess', playback_only = false,
        args = { options.python, helper, '--avatar', url, path },
    }, function(success, result)
        photo.job = nil
        s.photo_jobs = s.photo_jobs - 1
        if session == s and success and result and result.status == 0 then
            photo.path = path
        else
            os.remove(path)
        end
    end)
end

local function render_bitmap(s, rows, w, h)
    if not options.image_overlay or bitmap_failed then return false end
    if #rows == 0 then
        clear_bitmap(s)
        return true
    end
    for i = #rows, 1, -1 do
        local row = rows[i]
        row.photo = row.author ~= '' and photo_path(s, row.photo_url) or nil
        row.photo_url = nil
    end
    local keys = { w, h }
    for _, row in ipairs(rows) do
        keys[#keys + 1] = row.author
        keys[#keys + 1] = row.text
        keys[#keys + 1] = row.photo or ''
        keys[#keys + 1] = row.border or ''
    end
    local key = table.concat(keys, '\0')
    s.bitmap_wanted = key
    if s.bitmap_job or s.bitmap_rendered == key then return true end

    local width = math.max(1, math.floor(w / 5))
    local x, y = math.max(0, w - width - pixels(16, h)), pixels(top, h)
    local size = math.max(1, pixels(options.font_size, h))
    local pitch = math.max(1, pixels(row_pitch, h))
    local gap = math.max(1, pixels(message_gap, h))
    local height = h - y - pixels(bottom, h)
    if width <= 0 or height <= 0 then return true end
    local input, output = s.base .. '.render.json', s.base .. '.bgra'
    local request = utils.format_json({ rows = rows, width = width, height = height, size = size,
        pitch = pitch, gap = gap, text_font = options.text_font, emoji_font = options.emoji_font,
        arabic_font = options.arabic_font })
    local file = request and io.open(input, 'wb')
    if not file then
        bitmap_error(s, 'could not write image renderer input')
        return false
    end
    local written = file:write(request)
    local closed = file:close()
    if not written or not closed then
        os.remove(input)
        bitmap_error(s, 'could not write image renderer input')
        return false
    end
    s.bitmap_job = mp.command_native_async({ name = 'subprocess', playback_only = false,
        capture_stderr = true, args = { options.python, helper, input, output },
    }, function(success, result, err)
        s.bitmap_job = nil
        os.remove(input)
        if session == s then
            if not success or not result or result.status ~= 0 then
                local detail = result and (result.stderr or ''):match('%S.*')
                bitmap_error(s, detail or err or (options.python .. ': '
                    .. ((result and result.error_string) or 'image renderer failed')))
            elseif s.bitmap_wanted == key then
                local ok, detail = mp.commandv('overlay-add', 0, x, y, output, 0, 'bgra', width, height, width * 4)
                if ok then
                    s.bitmap_visible, s.bitmap_rendered = true, key
                else
                    bitmap_error(s, detail)
                end
            end
        end
        os.remove(output)
    end)
    return true
end

local function wrap_ass(row, width)
    -- ASS events cannot set per-event wrap margins. Estimate advances in the text fallback.
    local author = row.author ~= '' and row.author .. ': ' or ''
    local text = author .. row.text
    local lines, first, last, used = {}, nil, nil, 0
    local limit = math.max(1, width - 4) / options.font_size
    local function finish()
        local name = first <= #author and text:sub(first, math.min(last, #author)) or ''
        local message = text:sub(math.max(first, #author + 1), last)
        lines[#lines + 1] = '{\\1c&HFFDDAA&}' .. escape_ass(name) .. '{\\1c&HFFFFFF&}' .. escape_ass(message)
        first, last, used = nil, nil, 0
    end
    for start, word in text:gmatch('()(%S+)') do
        local chars, length = {}, 0
        for offset, char in word:gmatch('()([%z\1-\127\194-\244][\128-\191]*)') do
            local advance = #char == 1 and (char:match('[MW@%%]') and 1 or 0.65) or 1
            chars[#chars + 1] = { start + offset - 1, #char, advance }
            length = length + advance
        end
        local space = last and (start - last - 1) * 0.35 or 0
        if first and used + space + length > limit then finish() else used = used + space end
        for _, char in ipairs(chars) do
            if first and used + char[3] > limit then finish() end
            first = first or char[1]
            last, used = char[1] + char[2] - 1, used + char[3]
        end
    end
    if first then finish() end
    return lines
end

local function ass_border(color, left, top_y, width, height, osd_height)
    -- Use subpixel ASS drawing units to keep the stroke 2 screen pixels at any scale.
    local w, h = width * 8, height * 8
    local t = math.min(math.floor(2 * 720 * 8 / osd_height + 0.5), w, h)
    local function rect(x0, y0, x1, y1)
        return ('m %d %d l %d %d %d %d %d %d '):format(x0, y0, x1, y0, x1, y1, x0, y1)
    end
    local bgr = color:sub(6, 7) .. color:sub(4, 5) .. color:sub(2, 3)
    return ('{\\an7\\pos(%d,%d)\\bord0\\shad0\\1c&H%s&\\p4}'):format(left, top_y, bgr)
        .. rect(0, 0, w, t) .. rect(0, h - t, w, h)
        .. rect(0, t, t, h - t) .. rect(w - t, t, w, h - t)
end

local chat_hidden = false
local function render(s, now)
    if chat_hidden then return end
    local rows = s.rows
    local t = s.live and now or mp.get_property_number('time-pos')
    local w, h = mp.get_osd_size()
    local visible = {}
    if t and w > 0 and h > 0 then
        local last = last_at_or_before(rows, t)
        for i = math.max(1, last - row_limit + 1), last do
            local row = rows[i]
            visible[#visible + 1] = { author = row.author, text = row.text, photo_url = row.photo_url, border = row.border }
        end
    end
    if render_bitmap(s, visible, w, h) then return end

    local res_x = h > 0 and math.floor(720 * w / h + 0.5) or 0
    local width = math.max(1, math.floor(res_x / 5))
    local left = math.max(0, res_x - width - 16)
    local blocks, used = {}, 0
    local available = 720 - top - bottom
    for i = #visible, 1, -1 do
        local row = visible[i]
        local pad = row.border and math.ceil(4 * 720 / h) or 0
        local lines = wrap_ass(row, width - 2 * pad)
        local height = #lines * row_pitch + 2 * pad
        if #blocks > 0 and used + message_gap + height > available then break end
        used = used + height + (#blocks > 0 and message_gap or 0)
        blocks[#blocks + 1] = { lines = lines, border = row.border, pad = pad }
    end
    local events, y = {}, top
    for i = #blocks, 1, -1 do
        local block = blocks[i]
        local start, pad = y, block.pad
        local text_left, text_right = left + pad, left + width - pad
        y = y + pad
        for _, line in ipairs(block.lines) do
            if y + row_pitch + pad > 720 - bottom or text_right <= text_left then break end
            local tags = ('{\\an7\\pos(%d,%d)\\clip(%d,%d,%d,%d)\\q2\\fs%g\\bord2\\shad0\\3c&H000000&}')
                :format(text_left + 2, y, text_left, start + pad, text_right, 720 - bottom, options.font_size)
            events[#events + 1] = tags .. line
            y = y + row_pitch
        end
        y = math.min(y + pad, 720 - bottom)
        if block.border and y > start then
            events[#events + 1] = ass_border(block.border, left, start, width, y - start, h)
        end
        y = y + message_gap
    end
    local data = table.concat(events, '\n')
    if data == overlay.data and (data == '' or res_x == overlay.res_x) then return end
    overlay.data = data
    if data == '' then
        overlay:remove()
    else
        overlay.res_x, overlay.res_y = res_x, 720
        overlay:update()
    end
end

local function tick(s)
    local now = mp.get_time()
    if not s.input_done then poll_file(s, now) end
    if s.unsorted then
        table.sort(s.rows, function(a, b)
            if a.t == b.t then return a.order < b.order end
            return a.t < b.t
        end)
        s.unsorted = false
    end
    if s.live and #s.rows > row_limit then
        local recent = {}
        for i = #s.rows - row_limit + 1, #s.rows do recent[#recent + 1] = s.rows[i] end
        s.rows = recent
    end
    render(s, now)
end

local function clean_files(s)
    -- The reserved temporary basename also prefixes yt-dlp's fragment files.
    local dir, base = utils.split_path(s.base)
    for _, name in ipairs(utils.readdir(dir == '' and '.' or dir, 'files') or {}) do
        if name:sub(1, #base + 1) == base .. '.' then os.remove(dir .. name) end
    end
    os.remove(s.base)
end

local function stop()
    local s = session
    if not s then return end
    session = nil
    s.timer:kill()
    clear_bitmap(s)
    if s.bitmap_job then mp.abort_async_command(s.bitmap_job) end
    for _, photo in pairs(s.photos) do
        if photo.job then mp.abort_async_command(photo.job) end
    end
    if s.job then mp.abort_async_command(s.job) end
    clean_files(s)
    overlay:remove()
    overlay.data = ''
end

local function start()
    stop()
    local path = mp.get_property('path')
    local url = youtube_url(path)
    local sidecar = not url and local_sidecar(path)
    if not url and not sidecar then return end
    local ok, base = pcall(os.tmpname)
    if not ok or not base then
        msg.warn('Could not create a temporary file for YouTube chat')
        return
    end
    local s = { base = base, filename = sidecar or base .. '.live_chat.json', offset = 0, partial = '', rows = {},
        photos = {}, photo_jobs = 0, photo_serial = 0 }
    session = s
    s.timer = mp.add_periodic_timer(0.2, function() tick(s) end)
    if sidecar then
        s.local_chat, s.done = true, true
        tick(s)
        return
    end
    s.job = mp.command_native_async({
        name = 'subprocess', playback_only = false, capture_stderr = true,
        args = { options.yt_dlp, '--ignore-config', '--no-playlist', '--skip-download',
            '--write-subs', '--sub-langs', 'live_chat', '--sub-format', 'json', '--no-part',
            '--quiet', '--output', base:gsub('%%', '%%%%') .. '.%(ext)s', '--', url },
    }, function(success, result, err)
        s.job = nil
        if session ~= s then
            clean_files(s)
            return
        end
        s.done = true
        local info = utils.file_info(s.filename)
        if not info then s.input_done = true end
        if not success or not result or result.status ~= 0 then
            local detail = result and (result.stderr or ''):match('%S.*')
            msg.warn('Could not fetch YouTube chat: ' .. (detail or err or (result and result.error_string) or 'yt-dlp failed'))
        elseif not info or info.size == 0 then
            msg.verbose('YouTube did not provide any chat data')
        end
        tick(s)
    end)
end

mp.add_key_binding('Ctrl+j', 'toggle-chat', function()
    chat_hidden = not chat_hidden
    if not session then return end

    if chat_hidden then
        clear_bitmap(session)
        overlay:remove()
        overlay.data = ''
    else
        render(session, mp.get_time())
    end
end)

mp.register_event('file-loaded', start)
mp.register_event('end-file', stop)
mp.register_event('shutdown', stop)
mp.register_event('seek', function()
    if session and not session.live then
        clear_bitmap(session)
        render(session, mp.get_time())
    end
end)
