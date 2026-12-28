#!/usr/bin/env python3
"""Real NSOpenPanel acceptance in an isolated signed Host with probe-enabled native library.

Drives the real out-of-process macOS NSOpenPanel sheet (via panel_ax targeting
ONLY the isolated Host PID) with zero bypassing of panel selection or completedPanel.URLs:
- Multi-filter X.com accept uses custom merged-UTType NSOpenPanel (fixing CEF's
  filter[0]-only bug) while single-filter (video/*), unrestricted, and folder
  (webkitdirectory) dialogs delegate to Chromium's native NSOpenPanel.
- Real selection & confirmation of ordinary MP4, cross-volume /Volumes/storage2
  file symlink, navigation into cross-volume directory symlink + picking inner MP4,
  Format dropdown toggle (Supported Files <-> All Files) + extensionless-target
  symlink, and real webpage DOM File.name / File.type / SHA-256 / <video> playback.
- Cancel flow, Agent click on visible Host tab, Remote Viewer takeover cancelling
  BOTH custom and native open sheets, Remote Viewer suppression & early control
  release delayed trigger (including overlapping unrelated Agent and physical
  local Host clicks during the strict 5s Viewer cooldown), Remote Viewer
  mouse-held release/disconnect followed by Agent/local recovery after cooldown,
  hidden tab suppression, preserved CLI upload checked on cli_tab, and tab close
  cleanup.
"""
import argparse
import asyncio
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import uuid

from managed_engine import Managed
import upstream_probe


class FileDialogFixture(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        page = '''<!doctype html>
<meta charset="utf-8">
<title>File dialog fixture</title>
<input id="media" type="file" multiple
       accept="image/jpeg,image/png,image/webp,image/gif,video/mp4,video/quicktime"
       style="position:fixed;left:20px;top:20px;width:220px;height:50px">
<input id="video-any" type="file" accept="video/*"
       style="position:fixed;left:20px;top:80px;width:220px;height:50px">
<input id="any-file" type="file"
       style="position:fixed;left:20px;top:140px;width:220px;height:50px">
<input id="folder" type="file" webkitdirectory
       style="position:fixed;left:20px;top:200px;width:220px;height:50px">
<input id="cli-upload" type="file"
       style="position:fixed;left:20px;top:260px;width:220px;height:50px">
<button id="delayed-open"
        style="position:fixed;left:260px;top:20px;width:220px;height:50px"
        onclick="window.delayedClicks = (window.delayedClicks || 0) + 1; setTimeout(() => { window.delayedTriggered = (window.delayedTriggered || 0) + 1; document.querySelector('#media').click(); }, 150)">Delayed Add Media</button>
<button id="noop-btn"
        style="position:fixed;left:260px;top:80px;width:220px;height:50px"
        onclick="window.noopClicks = (window.noopClicks || 0) + 1; window.noopDelayedSeen = window.delayedTriggered || 0;">Noop Button</button>
<script>
window.inspectSelected = async (selector) => {
  const input = document.querySelector(selector);
  const items = [];
  for (const file of Array.from(input.files || [])) {
    const buffer = await file.arrayBuffer();
    const digest = await crypto.subtle.digest('SHA-256', buffer);
    const hex = Array.from(new Uint8Array(digest)).map(b => b.toString(16).padStart(2, '0')).join('');
    items.push({name: file.name, type: file.type, size: file.size, sha256: hex});
  }
  return items;
};
window.playSelectedVideo = async (selector, index) => {
  const input = document.querySelector(selector);
  const file = (input.files || [])[index];
  if (!file) return {error: 'missing file'};
  const video = document.createElement('video');
  video.muted = true;
  video.playsInline = true;
  document.body.appendChild(video);
  const url = URL.createObjectURL(file);
  const result = await new Promise(resolve => {
    let finished = false;
    let interval;
    const finish = (error) => {
      if (finished) return;
      finished = true;
      clearInterval(interval);
      clearTimeout(timeout);
      resolve({
        error,
        mediaError: video.error ? video.error.code : null,
        width: video.videoWidth,
        height: video.videoHeight,
        currentTime: video.currentTime,
        frames: video.getVideoPlaybackQuality().totalVideoFrames,
      });
    };
    const timeout = setTimeout(() => finish('Playback timed out'), 5000);
    video.onerror = () => finish(video.error ? video.error.message : 'video error');
    interval = setInterval(() => {
      if (video.currentTime > 0.08 && video.getVideoPlaybackQuality().totalVideoFrames >= 2) finish(null);
    }, 50);
    video.src = url;
    video.play().catch(err => finish(String(err)));
  });
  video.pause();
  video.removeAttribute('src');
  video.remove();
  URL.revokeObjectURL(url);
  return result;
};
</script>
'''.encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(page)))
        self.end_headers()
        self.wfile.write(page)

    def log_message(self, *_):
        pass


class FileDialogAcceptance(Managed):
    mock_keychain = True

    def panel_ax_path(self):
        path = self.args.panel_ax or (self.args.identity.parent / 'panel_ax')
        assert path.is_file(), f'Missing panel_ax helper at {path}'
        return path

    def ax_sync(self, *args):
        out = subprocess.check_output([str(self.panel_ax_path()), str(self.host.pid), *args], text=True, timeout=15)
        return json.loads(out)

    async def ax(self, *args):
        return await asyncio.to_thread(self.ax_sync, *args)

    def encode_mp4(self, target_path):
        target_path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([
            str(self.args.ffmpeg), '-hide_banner', '-loglevel', 'error',
            '-f', 'lavfi', '-i', 'testsrc2=size=160x96:rate=12',
            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000',
            '-t', '1.2', '-c:v', 'h264_videotoolbox', '-profile:v', 'baseline',
            '-b:v', '48k', '-c:a', 'aac', '-b:a', '24k',
            '-movflags', '+faststart', '-y', str(target_path),
        ], check=True, timeout=30)
        return hashlib.sha256(target_path.read_bytes()).hexdigest()

    async def evaluate(self, tab, expression):
        reply = await self.request(self.runs[0], 'probe.cdp', tab=tab,
                                   method='Runtime.evaluate', params={
                                       'expression': expression, 'awaitPromise': True,
                                       'returnByValue': True, 'userGesture': True})
        assert 'exceptionDetails' not in reply, reply
        return reply['result'].get('value')

    async def dialog(self, tab, action='status', **params):
        return await self.request(self.runs[0], 'probe.file-dialog', tab=tab, action=action, **params)

    async def wait_sheet(self, expected_open=True, expected_rows=None, expected_where=None, timeout=12):
        last_state = None
        async def ready():
            nonlocal last_state
            state = await self.ax('status')
            last_state = state
            if state['open'] != expected_open:
                return None
            if expected_open and expected_where is not None and state.get('where') != expected_where:
                return None
            if expected_open and expected_rows is not None:
                rows = set(state.get('rows', []))
                if not set(expected_rows).issubset(rows):
                    return None
            return state
        try:
            return await self.wait(ready, timeout=timeout)
        except AssertionError:
            raise AssertionError(f'wait_sheet timed out (expected_open={expected_open}, expected_where={expected_where}, last_state={last_state})')

    async def wait_selected_files(self, tab, selector, expected_count, timeout=10):
        last_items = None
        async def ready():
            nonlocal last_items
            items = await self.evaluate(tab, f"window.inspectSelected({json.dumps(selector)})")
            last_items = items
            return items if items is not None and len(items) == expected_count else None
        try:
            return await self.wait(ready, timeout=timeout)
        except AssertionError:
            raise AssertionError(f'wait_selected_files({selector}, expected={expected_count}) timed out; last={last_items}')

    async def validate(self, _):
        external_base = (
            Path(self.args.external_dir) / f'ctrlx-file-dialog-e2e-{uuid.uuid4().hex[:8]}'
            if self.args.external_dir
            else self.root / 'external-sim'
        )
        external_base.mkdir(parents=True, exist_ok=True)
        try:
            await self._run_scenarios(external_base)
        finally:
            if self.args.external_dir and external_base.exists():
                shutil.rmtree(external_base, ignore_errors=True)

    async def _run_scenarios(self, external_base):
        local_dir = self.root / 'local-media'
        local_dir.mkdir(parents=True, exist_ok=True)
        ext_sub = external_base / 'linked-folder'
        ext_sub.mkdir(parents=True, exist_ok=True)

        local_mp4 = local_dir / 'local.mp4'
        plain_blob = local_dir / 'plain_blob'
        same_dir_blob = local_dir / 'zzz_same_dir_blob'
        ext_mp4 = external_base / 'remote_clip.mp4'
        ext_inside_mp4 = ext_sub / 'inside.mp4'
        ext_blob = external_base / 'cas_blob_no_ext'
        ext_txt = external_base / 'notes.txt'

        local_sha = await asyncio.to_thread(self.encode_mp4, local_mp4)
        ext_sha = await asyncio.to_thread(self.encode_mp4, ext_mp4)
        plain_blob.write_text('unlinked-extensionless')
        shutil.copyfile(local_mp4, same_dir_blob)
        shutil.copyfile(ext_mp4, ext_inside_mp4)
        shutil.copyfile(ext_mp4, ext_blob)
        ext_txt.write_text('not-a-video')

        sym_file = local_dir / 'link_clip.mp4'
        sym_dir = local_dir / 'link_dir'
        sym_blob = local_dir / 'link_blob.mp4'
        sym_same_dir_blob = local_dir / 'aaa_same_dir_link.mp4'
        sym_txt = local_dir / 'link_notes.txt'
        sym_broken = local_dir / 'broken.mp4'
        os.symlink(ext_mp4, sym_file)
        os.symlink(ext_sub, sym_dir)
        os.symlink(ext_blob, sym_blob)
        os.symlink(same_dir_blob, sym_same_dir_blob)
        os.symlink(ext_txt, sym_txt)
        os.symlink(external_base / 'missing-video.mp4', sym_broken)

        expected_rows = [
            'aaa_same_dir_link.mp4', 'local.mp4', 'plain_blob', 'zzz_same_dir_blob',
            'link_clip.mp4', 'link_dir', 'link_blob.mp4', 'link_notes.txt', 'broken.mp4',
        ]

        run = self.runs[0]
        tab = self.tabs[0]
        await self.request(run, 'navigate', tab=tab, url=self.url + 'upload')
        await self.wait(lambda: self._tab_ready(tab))
        await self.request(run, 'show', tab=tab)
        await self.wait(lambda: self.evaluate(tab, "Boolean(document.querySelector('#media'))"))
        await asyncio.sleep(0.5)
        await self.dialog(tab, 'reset')
        await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))

        # 1. X.com multi-MIME #media -> custom merged-UTType NSOpenPanel (fixes CEF filter[0]-only bug).
        #    Real AX selection & confirmation of local.mp4 + cross-volume link_clip.mp4.
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        meta = await self.dialog(tab, 'status')
        assert meta['active'] is True and meta['isCustom'] is True and meta['isNative'] is False, meta
        assert meta['customOpenedCount'] == 1 and meta['nativeOpenedCount'] == 0, meta
        assert meta['hasFormatToggle'] is True and meta['allowAllFiles'] is False, meta
        assert meta['resolvesAliases'] is False and meta['allowedContentTypes'] == [], meta

        rows = (await self.ax('probe-rows'))['rows']
        assert rows['local.mp4']['rowSelected'] is True and rows['local.mp4']['okEnabled'] is True, rows
        assert rows['link_clip.mp4']['rowSelected'] is True and rows['link_clip.mp4']['okEnabled'] is True, rows
        assert rows['link_dir']['rowSelected'] is True and rows['link_dir']['okEnabled'] is True, rows
        assert rows['link_blob.mp4']['rowSelected'] is True and rows['link_blob.mp4']['okEnabled'] is True, rows
        # P3-3: even when aaa_same_dir_link.mp4 sorts alphabetically before zzz_same_dir_blob,
        # the same-directory extensionless regular file MUST stay disabled under Supported Files.
        assert rows['zzz_same_dir_blob']['rowSelected'] is False and rows['zzz_same_dir_blob']['okEnabled'] is False, rows
        assert rows['aaa_same_dir_link.mp4']['rowSelected'] is False and rows['aaa_same_dir_link.mp4']['okEnabled'] is False, rows
        assert rows['plain_blob']['rowSelected'] is False and rows['plain_blob']['okEnabled'] is False, rows
        assert rows['link_notes.txt']['rowSelected'] is False and rows['link_notes.txt']['okEnabled'] is False, rows
        assert rows['broken.mp4']['rowSelected'] is False and rows['broken.mp4']['okEnabled'] is False, rows
        self.passed('Real NSOpenPanel for X-style multi-MIME enables MP4 + cross-volume + extensionless-target symlinks and greys out txt, unlinked blob and broken symlink')

        # 1a. Actually select ordinary local.mp4 and press the real Open button!
        picked_local = await self.ax('pick', 'local.mp4')
        assert picked_local['matched'] == 1 and picked_local['okEnabled'] is True and picked_local['pressed'] is True, picked_local
        await self.wait_sheet(False)
        dom_local = await self.wait_selected_files(tab, '#media', 1)
        assert dom_local[0]['name'] == 'local.mp4' and dom_local[0]['type'] == 'video/mp4' and dom_local[0]['sha256'] == local_sha, dom_local

        # 1b. Actually select cross-volume symlink link_clip.mp4 (and test multi-selection if AX multi-row is supported)
        #     and verify real DOM File.name / File.type / SHA-256 / <video> playback!
        await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        picked_multi = await self.ax('pick', 'local.mp4', 'link_clip.mp4')
        assert picked_multi['matched'] == 2 and picked_multi['okEnabled'] is True and picked_multi['pressed'] is True, picked_multi
        await self.wait_sheet(False)
        if picked_multi['selectedCount'] == 2:
            dom_files = await self.wait_selected_files(tab, '#media', 2)
            by_name = {f['name']: f for f in dom_files}
            assert set(by_name.keys()) == {'local.mp4', 'remote_clip.mp4'}, dom_files
            assert by_name['local.mp4']['type'] == 'video/mp4' and by_name['local.mp4']['sha256'] == local_sha, dom_files
            assert by_name['remote_clip.mp4']['type'] == 'video/mp4' and by_name['remote_clip.mp4']['sha256'] == ext_sha, dom_files
            clip_idx = next(i for i, f in enumerate(dom_files) if f['name'] == 'remote_clip.mp4')
        else:
            # Open again and pick cross-volume link_clip.mp4 directly so it is explicitly confirmed through real NSOpenPanel.
            await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))
            await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
            await self.wait_sheet(True, expected_rows=expected_rows)
            picked_sym = await self.ax('pick', 'link_clip.mp4')
            assert picked_sym['matched'] == 1 and picked_sym['okEnabled'] is True and picked_sym['pressed'] is True, picked_sym
            await self.wait_sheet(False)
            dom_files = await self.wait_selected_files(tab, '#media', 1)
            assert dom_files[0]['name'] == 'remote_clip.mp4' and dom_files[0]['type'] == 'video/mp4' and dom_files[0]['sha256'] == ext_sha, dom_files
            clip_idx = 0
        playback = await self.evaluate(tab, f"window.playSelectedVideo('#media', {clip_idx})")
        assert playback['error'] is None and playback['mediaError'] is None, playback
        assert playback['width'] == 160 and playback['height'] == 96 and playback['frames'] >= 2, playback
        self.passed(f"Real NSOpenPanel confirmation delivers ordinary MP4 + cross-volume symlink MP4 (multiSelected={picked_multi['selectedCount']}) with valid video/mp4 playback")

        # Pick local.mp4 once so Chromium's last_selected_directory is local-media before testing native panels in step 2.
        await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        assert (await self.ax('pick', 'local.mp4'))['pressed'] is True
        await self.wait_sheet(False)

        # 2. Native-first policy (P2-2): single-filter video/* (#video-any), unrestricted (#any-file),
        #    and folder (#folder / webkitdirectory) delegate to Chromium's NATIVE NSOpenPanel.
        #    Because step 1 confirmed local.mp4 in local-media, Chromium's native panel opens in local-media too!
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=105)
        await self.wait_sheet(True, expected_rows=expected_rows)
        meta = await self.dialog(tab, 'status')
        assert meta['isNative'] is True and meta['isCustom'] is False and meta['nativeOpenedCount'] == 1, meta
        rows = (await self.ax('probe-rows'))['rows']
        assert rows['local.mp4']['rowSelected'] is True and rows['link_clip.mp4']['rowSelected'] is True, rows
        assert rows['link_dir']['rowSelected'] is True and rows['link_notes.txt']['rowSelected'] is False, rows
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        assert await self.evaluate(tab, "document.querySelector('#video-any').files.length === 0")
        self.passed('Single-filter video/* delegates to Chromium native NSOpenPanel, enables cross-volume symlinks, and Cancel leaves input empty')

        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=165)
        await self.wait_sheet(True, expected_rows=expected_rows)
        meta = await self.dialog(tab, 'status')
        assert meta['isNative'] is True and meta['isCustom'] is False and meta['nativeOpenedCount'] == 2, meta
        rows = (await self.ax('probe-rows'))['rows']
        assert rows['local.mp4']['rowSelected'] is True and rows['link_notes.txt']['rowSelected'] is True, rows
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        self.passed('Unrestricted input delegates to Chromium native NSOpenPanel cleanly')

        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=225)
        await self.wait_sheet(True, expected_rows=expected_rows)
        meta = await self.dialog(tab, 'status')
        assert meta['isNative'] is True and meta['isCustom'] is False and meta['nativeOpenedCount'] == 3, meta
        rows = (await self.ax('probe-rows'))['rows']
        assert rows['link_dir']['rowSelected'] is True, rows
        assert rows['local.mp4']['rowSelected'] is False and rows['link_clip.mp4']['rowSelected'] is False, rows
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        self.passed('webkitdirectory folder picker delegates to Chromium native NSOpenPanel and enables cross-volume directory symlink')

        # 3. Real cross-volume directory symlink navigation through NSOpenPanel (link_dir -> linked-folder -> inside.mp4).
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        enter = await self.ax('pick', 'link_dir')
        assert enter['matched'] == 1 and enter['pressed'] is True, enter
        await self.wait_sheet(True, expected_where='linked-folder', expected_rows=['inside.mp4'])
        pick_inside = await self.ax('pick', 'inside.mp4')
        assert pick_inside['matched'] == 1 and pick_inside['pressed'] is True, pick_inside
        await self.wait_sheet(False)
        dom_inside = await self.wait_selected_files(tab, '#media', 1)
        assert dom_inside[0]['name'] == 'inside.mp4' and dom_inside[0]['type'] == 'video/mp4' and dom_inside[0]['sha256'] == ext_sha, dom_inside
        play_inside = await self.evaluate(tab, "window.playSelectedVideo('#media', 0)")
        assert play_inside['error'] is None and play_inside['frames'] >= 2, play_inside
        self.passed('Real NSOpenPanel navigates into cross-volume directory symlink and delivers playable inside.mp4')

        # 4. P2-4: Real selection of extensionless-target symlink link_blob.mp4 under DEFAULT Supported Files,
        #    confirming DOM receives exact link_blob.mp4 filename, video/mp4 MIME, SHA-256 bytes, and <video> playback;
        #    plus real Format dropdown toggle (Supported Files <-> All Files).
        await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        rows_filtered = (await self.ax('probe-rows'))['rows']
        assert rows_filtered['link_blob.mp4']['rowSelected'] is True and rows_filtered['link_blob.mp4']['okEnabled'] is True, rows_filtered
        assert rows_filtered['plain_blob']['rowSelected'] is False and rows_filtered['link_notes.txt']['rowSelected'] is False, rows_filtered
        assert (await self.ax('set-popup', 'All Files'))['changed'] is True
        await asyncio.sleep(0.35)
        rows_all = (await self.ax('probe-rows'))['rows']
        assert rows_all['link_notes.txt']['rowSelected'] is True and rows_all['plain_blob']['rowSelected'] is True, rows_all
        assert rows_all['broken.mp4']['rowSelected'] is False, rows_all
        assert (await self.ax('set-popup', 'Supported Files'))['changed'] is True
        await asyncio.sleep(0.35)
        rows_back = (await self.ax('probe-rows'))['rows']
        assert rows_back['link_notes.txt']['rowSelected'] is False and rows_back['plain_blob']['rowSelected'] is False, rows_back
        assert rows_back['link_blob.mp4']['rowSelected'] is True, rows_back
        pick_blob = await self.ax('pick', 'link_blob.mp4')
        assert pick_blob['matched'] == 1 and pick_blob['pressed'] is True, pick_blob
        await self.wait_sheet(False)
        dom_blob = await self.wait_selected_files(tab, '#media', 1)
        assert dom_blob[0]['name'] == 'link_blob.mp4' and dom_blob[0]['type'] == 'video/mp4' and dom_blob[0]['sha256'] == ext_sha, dom_blob
        play_blob = await self.evaluate(tab, "window.playSelectedVideo('#media', 0)")
        assert play_blob['error'] is None and play_blob['frames'] >= 2, play_blob
        self.passed('Real Supported Files panel selects extensionless-target link_blob.mp4 with link_blob.mp4 name, video/mp4 MIME, SHA-256 bytes and playback; Format toggle verified')

        # 4b. P3-3: Under Supported Files, a same-directory extensionless regular file
        #     (zzz_same_dir_blob) never leaks into enabled state even when aaa_same_dir_link.mp4
        #     sorts before it; switching Format to All Files lets the user pick
        #     aaa_same_dir_link.mp4 with aaa_same_dir_link.mp4 + video/mp4 preserved, while
        #     explicitly picking zzz_same_dir_blob under All Files remains distinct.
        await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        rows_same = (await self.ax('probe-rows'))['rows']
        assert rows_same['zzz_same_dir_blob']['rowSelected'] is False and rows_same['zzz_same_dir_blob']['okEnabled'] is False, rows_same
        assert rows_same['aaa_same_dir_link.mp4']['rowSelected'] is False and rows_same['aaa_same_dir_link.mp4']['okEnabled'] is False, rows_same
        assert (await self.ax('set-popup', 'All Files'))['changed'] is True
        await asyncio.sleep(0.35)
        pick_same = await self.ax('pick', 'aaa_same_dir_link.mp4')
        assert pick_same['matched'] == 1 and pick_same['pressed'] is True, pick_same
        await self.wait_sheet(False)
        dom_same = await self.wait_selected_files(tab, '#media', 1)
        assert dom_same[0]['name'] == 'aaa_same_dir_link.mp4' and dom_same[0]['type'] == 'video/mp4' and dom_same[0]['sha256'] == local_sha, dom_same
        play_same = await self.evaluate(tab, "window.playSelectedVideo('#media', 0)")
        assert play_same['error'] is None and play_same['frames'] >= 2, play_same
        self.passed('P3-3: Same-directory extensionless target never leaks under Supported Files; All Files selection of aaa_same_dir_link.mp4 preserves video/mp4 playback')

        # Reset Chromium's last_directory back to local-media by picking local.mp4 once.
        await self.dialog(tab, 'setInitialDir', path=str(local_dir.resolve()))
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True, expected_rows=expected_rows)
        assert (await self.ax('pick', 'local.mp4'))['pressed'] is True
        await self.wait_sheet(False)

        # 5. Agent click on visible Host tab opens real native NSOpenPanel for Host confirmation.
        await self.request(run, 'click', tab=tab, selector='#video-any')
        await self.wait_sheet(True, expected_rows=expected_rows)
        assert (await self.ax('pick', 'link_clip.mp4'))['pressed'] is True
        await self.wait_sheet(False)
        agent_files = await self.wait_selected_files(tab, '#video-any', 1)
        assert agent_files[0]['name'] == 'remote_clip.mp4' and agent_files[0]['type'] == 'video/mp4' and agent_files[0]['sha256'] == ext_sha, agent_files
        self.passed('Agent click on visible Host tab opens real Host confirmation sheet and delivers cross-volume MP4')

        # 6. Remote Viewer takeover cancels BOTH custom (#media) AND native (#video-any) open sheets immediately.
        #    Test takeover on separate tabs so releasing Viewer control on those tabs does not put the
        #    unrelated main tab into 5s post-release cooldown (and verify redundant release on uncontrolled
        #    main tab is a no-op with 0ms delay).
        tab_takeover_custom = (await self.request(run, 'open', url=self.url + 'upload'))['id']
        await self.wait(lambda: self._tab_ready(tab_takeover_custom))
        await self.request(run, 'show', tab=tab_takeover_custom)
        await asyncio.sleep(0.25)
        await self.request(run, 'probe.external-app', tab=tab_takeover_custom, action='click', x=80, y=45)
        await self.wait_sheet(True)
        lease = f'viewer-lease-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab_takeover_custom, lease=lease))['accepted'] is True
        await self.wait_sheet(False)
        assert (await self.request(run, 'probe.remote-control', tab=tab_takeover_custom, lease=None))['accepted'] is True
        await self.request(run, 'close', tab=tab_takeover_custom)

        tab_takeover_native = (await self.request(run, 'open', url=self.url + 'upload'))['id']
        await self.wait(lambda: self._tab_ready(tab_takeover_native))
        await self.request(run, 'show', tab=tab_takeover_native)
        await asyncio.sleep(0.25)
        await self.request(run, 'probe.external-app', tab=tab_takeover_native, action='click', x=80, y=105)
        await self.wait_sheet(True)
        lease_native = f'viewer-lease-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab_takeover_native, lease=lease_native))['accepted'] is True
        await self.wait_sheet(False)
        assert (await self.request(run, 'probe.remote-control', tab=tab_takeover_native, lease=None))['accepted'] is True
        await self.request(run, 'close', tab=tab_takeover_native)

        # Redundant release on an uncontrolled tab must NOT start a spurious cooldown.
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=None))['accepted'] is True
        self.passed('Remote Viewer takeover immediately cancels both custom and native open Host file dialog sheets')

        # 6b. P2-5 regression: same-window two-tab interleaved native panel ownership.
        #     Tab A opens a native panel and cancels normally; Tab B in the SAME Mac window opens
        #     a file dialog; Viewer takeover and closing Tab A must NOT dismiss Tab B's open sheet.
        tab_a = (await self.request(run, 'open', url=self.url + 'upload'))['id']
        await self.wait(lambda: self._tab_ready(tab_a))
        await self.request(run, 'show', tab=tab_a)
        await asyncio.sleep(0.25)
        await self.request(run, 'probe.external-app', tab=tab_a, action='click', x=80, y=105)
        await self.wait_sheet(True)
        meta_a = await self.dialog(tab_a, 'status')
        assert meta_a['isNative'] is True, meta_a
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)

        await self.request(run, 'show', tab=tab)
        await asyncio.sleep(0.25)
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=105)
        await self.wait_sheet(True, expected_rows=['remote_clip.mp4'])
        lease_a = f'viewer-lease-a-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab_a, lease=lease_a))['accepted'] is True
        await asyncio.sleep(0.25)
        assert (await self.ax('status'))['open'] is True, 'Viewer takeover on Tab A cancelled Tab B open dialog!'
        assert (await self.request(run, 'probe.remote-control', tab=tab_a, lease=None))['accepted'] is True
        await self.request(run, 'close', tab=tab_a)
        await asyncio.sleep(0.25)
        assert (await self.ax('status'))['open'] is True, 'Closing Tab A cancelled Tab B open dialog!'
        assert (await self.ax('pick', 'remote_clip.mp4'))['pressed'] is True
        await self.wait_sheet(False)
        tab_b_files = await self.wait_selected_files(tab, '#video-any', 1)
        assert tab_b_files[0]['name'] == 'remote_clip.mp4' and tab_b_files[0]['sha256'] == ext_sha, tab_b_files
        self.passed('Same-window Tab A cancel/takeover/close never dismisses Tab B open file dialog')

        # 7. Remote Viewer click while holding control is suppressed; delayed trigger after early release
        #    remains suppressed EVEN WHEN Agent sends an unrelated click (#noop-btn) during the 5s window (P2-3)!
        lease2 = f'viewer-lease-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=lease2))['accepted'] is True
        frame = await self.request(run, 'probe.remote', tab=tab, request={'action': 'frame'})
        gen = frame['generation']
        before_suppressed = (await self.dialog(tab, 'status'))['suppressedCount']
        for event_type, buttons in [('mousePressed', 1), ('mouseReleased', 0)]:
            await self.request(run, 'probe.remote', tab=tab, request={
                'action': 'mouse', 'lease': lease2, 'generation': gen,
                'type': event_type, 'button': 'left', 'x': 80, 'y': 45,
                'buttons': buttons, 'clickCount': 1,
            })
        await asyncio.sleep(0.3)
        status = await self.dialog(tab, 'status')
        assert status['active'] is False and status['suppressedCount'] > before_suppressed, status
        self.passed('Remote Viewer click while holding control suppresses file dialog')

        before_suppressed = status['suppressedCount']
        for event_type, buttons in [('mousePressed', 1), ('mouseReleased', 0)]:
            await self.request(run, 'probe.remote', tab=tab, request={
                'action': 'mouse', 'lease': lease2, 'generation': gen,
                'type': event_type, 'button': 'left', 'x': 320, 'y': 45,
                'buttons': buttons, 'clickCount': 1,
            })
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=None))['accepted'] is True
        # Overlapping unrelated Agent click right before the 150ms delayed Viewer timer fires:
        await self.request(run, 'click', tab=tab, selector='#noop-btn')
        await self.wait(lambda: self.evaluate(tab, "(window.delayedTriggered || 0) >= 1"))
        await asyncio.sleep(0.25)
        assert await self.evaluate(tab, "window.delayedClicks === 1 && window.delayedTriggered === 1 && window.noopClicks === 1")
        status = await self.dialog(tab, 'status')
        assert status['active'] is False and (await self.ax('status'))['open'] is False and status['suppressedCount'] > before_suppressed, status
        self.passed('Overlapping unrelated Agent click during Viewer post-ACK window still suppresses delayed Viewer file dialog')

        # 7b. P2-3 strict 5s Viewer cooldown (user ruling): unrelated PHYSICAL LOCAL HOST click
        #     on #noop-btn (320, 105) before the 150ms delayed Viewer timer fires MUST ALSO keep
        #     suppressing the delayed Viewer file dialog; after the 5s cooldown expires, local Host
        #     click on #media opens cleanly.
        before_delayed = await self.evaluate(tab, "window.delayedTriggered || 0")
        before_noop = await self.evaluate(tab, "window.noopClicks || 0")
        before_suppressed = (await self.dialog(tab, 'status'))['suppressedCount']
        lease2b = f'viewer-lease-local-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=lease2b))['accepted'] is True
        frame2b = await self.request(run, 'probe.remote', tab=tab, request={'action': 'frame'})
        for event_type, buttons in [('mousePressed', 1), ('mouseReleased', 0)]:
            await self.request(run, 'probe.remote', tab=tab, request={
                'action': 'mouse', 'lease': lease2b, 'generation': frame2b['generation'],
                'type': event_type, 'button': 'left', 'x': 320, 'y': 45,
                'buttons': buttons, 'clickCount': 1,
            })
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=None))['accepted'] is True
        # Physical local Host click on unrelated #noop-btn BEFORE the 150ms Viewer timer fires:
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=320, y=105)
        await self.wait(lambda: self.evaluate(tab, f"(window.delayedTriggered || 0) >= {before_delayed + 1}"))
        await asyncio.sleep(0.25)
        noop_state = await self.evaluate(tab, "({clicks: window.noopClicks || 0, delayedSeen: window.noopDelayedSeen})")
        assert noop_state['clicks'] >= before_noop + 1 and noop_state['delayedSeen'] == before_delayed, noop_state
        status = await self.dialog(tab, 'status')
        assert status['active'] is False and (await self.ax('status'))['open'] is False and status['suppressedCount'] > before_suppressed, status
        self.passed('Overlapping unrelated physical local Host click during Viewer 5s cooldown still suppresses delayed Viewer file dialog')

        # 7c. P2-3 delayed release regression: Viewer clicks + releases mouse, then holds control
        #     for 4.0s BEFORE releasing control. The strict 5s cooldown MUST be measured from control
        #     release time (so 1.5s after release — 5.5s after mouseReleased ACK — BOTH physical local
        #     Host clicks and Agent clicks remain suppressed; after full 5s post-release, both recover).
        lease_hold = f'viewer-lease-hold-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=lease_hold))['accepted'] is True
        frame_hold = await self.request(run, 'probe.remote', tab=tab, request={'action': 'frame'})
        for event_type, buttons in [('mousePressed', 1), ('mouseReleased', 0)]:
            await self.request(run, 'probe.remote', tab=tab, request={
                'action': 'mouse', 'lease': lease_hold, 'generation': frame_hold['generation'],
                'type': event_type, 'button': 'left', 'x': 10, 'y': 10,
                'buttons': buttons, 'clickCount': 1,
            })
        await asyncio.sleep(4.0)
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=None))['accepted'] is True
        await asyncio.sleep(1.5)
        before_suppressed = (await self.dialog(tab, 'status'))['suppressedCount']
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.request(run, 'click', tab=tab, selector='#video-any')
        await asyncio.sleep(0.3)
        status = await self.dialog(tab, 'status')
        assert status['active'] is False and (await self.ax('status'))['open'] is False and status['suppressedCount'] >= before_suppressed + 2, status
        await asyncio.sleep(3.6)
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True)
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        self.passed('P2-3: 5s Viewer cooldown is measured from control release time even after holding control 4s past mouseReleased ACK')

        # 8. P2-3 regression: Remote Viewer presses mouse and disconnects/releases control (triggering
        #    tracked DispatchRemotePointerRelease) -> WITHOUT any physical local Host click, after the
        #    bounded 5s post-ACK window expires, Agent clicks #video-any and Host confirmation sheet opens cleanly!
        lease3 = f'viewer-lease-{uuid.uuid4().hex[:8]}'
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=lease3))['accepted'] is True
        frame3 = await self.request(run, 'probe.remote', tab=tab, request={'action': 'frame'})
        await self.request(run, 'probe.remote', tab=tab, request={
            'action': 'mouse', 'lease': lease3, 'generation': frame3['generation'],
            'type': 'mousePressed', 'button': 'left', 'x': 10, 'y': 10,
            'buttons': 1, 'clickCount': 1,
        })
        assert (await self.request(run, 'probe.remote-control', tab=tab, lease=None))['accepted'] is True
        await asyncio.sleep(5.2)
        await self.request(run, 'click', tab=tab, selector='#video-any')
        await self.wait_sheet(True)
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        self.passed('After Viewer mouse-held release and bounded 5s cooldown, Agent opens Host file dialog without physical local click')

        # Physical local Host click also opens cleanly once the 5s Viewer cooldown expires.
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True)
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        self.passed('Physical local Host click opens file dialog cleanly after Viewer 5s cooldown expires')

        # 9. Hidden tab never opens a background file dialog and resumes cleanly when visible.
        await self.request(run, 'probe.remote-view', tab=tab, action='hide')
        before_opened = (await self.dialog(tab, 'status'))['openedCount']
        await self.request(run, 'click', tab=tab, selector='#video-any')
        await self.evaluate(tab, "document.querySelector('#video-any').click()")
        await asyncio.sleep(0.35)
        status = await self.dialog(tab, 'status')
        assert status['active'] is False and status['openedCount'] == before_opened, status
        await self.request(run, 'probe.remote-view', tab=tab, action='unhide')
        await self.request(run, 'click', tab=tab, selector='#video-any')
        await self.wait_sheet(True)
        assert (await self.ax('cancel'))['pressed'] is True
        await self.wait_sheet(False)
        self.passed('Hidden tab never opens a background file dialog and resumes cleanly when visible')

        # 10. P3-1 fix: Preserved CLI upload checks global totalOpenedCount (covering cli_tab)
        #     and live AX sheet status so any dialog opened on cli_tab would fail the check.
        cli_tab = (await self.cli_action(0, 'action', 'open', '--url', self.url + 'upload'))['result']['id']
        await self.cli_action(0, 'action', 'wait', '--tab', cli_tab)
        before_total_opened = (await self.dialog(tab, 'status'))['totalOpenedCount']
        await self.cli_action(0, 'command', '--tab', cli_tab, '--', 'upload', '#cli-upload', str(sym_file), ok=False)
        await self.cli_action(0, 'command', '--tab', cli_tab, '--', 'upload', '#cli-upload', str(local_mp4))
        cli_files = (await self.cli_action(0, 'command', '--tab', cli_tab, '--', 'eval',
                                           "window.inspectSelected('#cli-upload')"))['result']['result']
        assert len(cli_files) == 1 and cli_files[0]['name'] == 'local.mp4' and cli_files[0]['type'] == 'video/mp4' and cli_files[0]['sha256'] == local_sha, cli_files
        after_status = await self.dialog(tab, 'status')
        assert after_status['totalOpenedCount'] == before_total_opened, after_status
        assert (await self.ax('status'))['open'] is False
        self.passed('Preserved Agent CLI upload sets regular MP4 on cli_tab without opening any dialog and preserves symlink guardrail')

        # 11. Closing a tab while its file dialog sheet is open cleans up cleanly.
        await self.request(run, 'probe.external-app', tab=tab, action='click', x=80, y=45)
        await self.wait_sheet(True)
        await self.request(run, 'close', tab=tab)
        await self.wait_sheet(False)
        await self.cli_action(0, 'action', 'close', '--tab', cli_tab)
        self.passed('Closing a tab with an active file dialog sheet cleans up cleanly')

    async def _tab_ready(self, tab):
        return next((t for t in await self.request(self.runs[0], 'tabs') if t['id'] == tab and not t['loading']), None)


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=lambda p: Path(p).resolve())
    parser.add_argument('engine', type=lambda p: Path(p).resolve())
    parser.add_argument('identity', type=lambda p: Path(p).resolve())
    parser.add_argument('--ffmpeg', type=Path, default=Path('/opt/homebrew/bin/ffmpeg'))
    parser.add_argument('--panel-ax', type=Path, default=None,
                        help='Optional path to compiled panel_ax helper (defaults to sibling of identity)')
    parser.add_argument('--external-dir', type=str, default='',
                        help='Optional external volume directory (e.g. /Volumes/storage2/...) for cross-volume symlinks')
    upstream_probe.Fixture = FileDialogFixture
    await FileDialogAcceptance(parser.parse_args()).run()


if __name__ == '__main__':
    asyncio.run(main())
