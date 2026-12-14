# YouTube chat for mpv

A Lua script that shows YouTube live chat in a transparent overlay aligned to the right edge of the mpv window.

## Install

Install a current `yt-dlp` and make sure it is on `PATH`. Copy `youtube-chat.lua` and `youtube-chat-render.py` into mpv’s `scripts` directory (usually `~/.config/mpv/scripts/` on Linux or `%APPDATA%\mpv\scripts\` on Windows). Or try it from this directory without copying the files:

```sh
mpv --script=./youtube-chat.lua 'https://www.youtube.com/watch?v=VIDEO_ID'
```

The script starts automatically for YouTube video URLs. It does not display comments on ordinary videos. Archived streams need a chat replay available on YouTube. Replay messages appear at their video timestamps, respect pause and seek, and may take time to load when seeking far ahead. Active streams display chat as it arrives; chat is not synced to video buffering, pausing, or DVR seeks. Chat takes up 20% of the window width on the right. Text is left-aligned and wraps within the column, with a gap between messages.

## Local chat replay

For a local video such as `video.mp4`, place `video.live_chat.json` next to it. The script reads the yt-dlp chat JSON lines and uses their stored offsets to follow playback. It does not run `yt-dlp` or modify the sidecar when playing a local file.

## Author photos and emoji

The image overlay shows a small author photo before the name when the chat data includes a supported thumbnail. Photos are fetched from YouTube’s image servers (including for local replays) and cached for the playback session. Missing or unavailable photos do not hide the name or message. Set `image_overlay=no` to use the text-only overlay without fetching photos.

For full-color Unicode emoji, install Python 3, Pillow with RAQM support, and **Noto Color Emoji**. The image renderer uses `fc-match` (Fontconfig) to find fonts; if it isn’t available, set `text_font` and `emoji_font` to full font file paths. YouTube channel emotes still appear as text shortcuts when available. Arabic text uses **Noto Naskh Arabic** when installed; set `arabic_font` to a font file path to override the automatic selection.

If the helper cannot run, the script logs the reason and uses mpv’s text overlay instead. To use text mode deliberately, set `image_overlay=no`. The text overlay can render monochrome Unicode emoji with the outline [Noto Emoji](https://github.com/google/fonts/tree/main/ofl/notoemoji) font.

## Options

Optionally create `script-opts/youtube-chat.conf` in your mpv configuration directory:

```ini
yt_dlp=yt-dlp
font_size=18
max_lines=0
image_overlay=yes
python=python3
text_font=
emoji_font=
arabic_font=
```

Messages stay visible until newer messages push them out. `max_lines=0` fits as many messages as the window height allows; set a positive value to cap the number of messages, including messages that wrap onto multiple lines.

`yt_dlp` can be a full executable path. The script uses a separate `yt-dlp` process to fetch chat without downloading the video, and does not read your `yt-dlp` configuration. If chat fails, check the mpv terminal log.
