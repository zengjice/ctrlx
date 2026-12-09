#!/usr/bin/env python3
"""Before-unload callbacks in the isolated signed native CEF acceptance app.

Uses private fixture identities/profile and the existing exact-page gateway.
No personal pages, credentials, real Agents or external browser are used.
"""
import argparse
import asyncio
import json
from pathlib import Path

from websockets.asyncio.client import connect
import upstream_probe
from upstream_probe import Probe
from integration import Fixture


class BeforeUnloadFixture(Fixture):
    def do_GET(self):
        body = b'''<!doctype html><meta charset="utf-8"><title>Leave-page fixture</title>
<button id="arm">Protect unsaved changes</button><p id="loads"></p>
<script>
window.loads=Number(sessionStorage.loads||0)+1;sessionStorage.loads=loads;
document.querySelector('#loads').textContent='loads='+loads;
document.querySelector('#arm').onclick=()=>{
  window.onbeforeunload=e=>{e.preventDefault();e.returnValue='unsaved fixture';};
};
</script>'''
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(body)


class PageCommandError(RuntimeError):
    pass


class BeforeUnload(Probe):
    native_gateway = True
    mock_keychain = True

    async def cdp(self, method, **params):
        self.next_id += 1
        wire_id = self.next_id
        await self.ws.send(json.dumps(dict(id=wire_id, method=method, params=params)))
        while True:
            value = json.loads(await asyncio.wait_for(self.ws.recv(), 10))
            if value.get('id') == wire_id:
                if 'error' in value:
                    raise PageCommandError(value['error']['message'])
                return value.get('result', {})
            self.events.append(value)

    async def dialog(self, kind='beforeunload'):
        while True:
            for index, value in enumerate(self.events):
                if value.get('method') == 'Page.javascriptDialogOpening':
                    self.events.pop(index)
                    assert value['params']['type'] == kind, value
                    assert value['params']['hasBrowserHandler'], value
                    return value
            self.events.append(json.loads(await asyncio.wait_for(self.ws.recv(), 10)))

    async def loaded(self, run, tab, url):
        async def ready():
            return any(t['id'] == tab and t['url'] == url and not t['loading']
                       for t in await self.request(run, 'tabs'))
        await self.wait(ready, 10)

    async def check_takeover(self, run, tab, expected):
        accepted = (await self.request(run, 'probe.remote-control', tab=tab, lease='pending-dialog-fixture'))['accepted']
        if accepted:
            assert (await self.request(run, 'probe.remote-control', tab=tab, lease=''))['accepted']
        assert accepted is expected, f'Takeover accepted={accepted}, expected={expected}'

    async def validate(self, _):
        first, other = self.runs
        tab, sibling = self.tabs
        await self.request(first, 'click', tab=tab, selector='#arm')
        await self.request(other, 'show', tab=sibling)
        assert 'loads=1' in (await self.request(first, 'read', tab=tab))['text']
        self.passed('switching tabs preserves the protected page without navigating')

        destination = self.url + 'legacy-navigation'
        await self.request(first, 'navigate', tab=tab, url=destination)
        await self.loaded(first, tab, destination)
        await self.request(first, 'click', tab=tab, selector='#arm')
        await self.request(first, 'probe.cdp', tab=tab, method='Runtime.evaluate',
                           params={'expression': 'setTimeout(()=>location.reload(),100)'})
        async def reloaded():
            return 'loads=3' in (await self.request(first, 'read', tab=tab))['text']
        await self.wait(reloaded, 10)
        await self.request(first, 'click', tab=tab, selector='#arm')
        await self.request(first, 'close', tab=tab)
        async def closed():
            return not any(t['id'] == tab for t in await self.request(first, 'tabs'))
        await self.wait(closed, 10)
        self.passed('original engine navigation, reload and close never open a native modal')

        url = self.url + 'managed-page'
        tab = (await self.request(first, 'open', url=url))['id']
        await self.loaded(first, tab, url)
        automatic = {'handled': True, 'completed': True, 'accepted': True}
        human = {'handled': False, 'completed': False, 'accepted': False}
        assert await self.request(first, 'probe.dialog-policy', tab=tab) == automatic
        assert await self.request(first, 'probe.dialog-policy', tab=tab, changedConversation=True) == human
        assert await self.request(first, 'probe.dialog-policy', tab=tab) == automatic
        self.passed('same-process conversation changes preserve old-page confirmation; current ownership still auto-continues')

        grant = await self.request(first, 'engine.attach', tab=tab)
        self.events, self.next_id = [], 0
        async with connect(grant['url']) as self.ws:
            await self.cdp('Page.enable')
            assert (await self.request(first, 'probe.remote-control', tab=tab, lease='dialog-fixture'))['accepted']
            try:
                assert await self.request(first, 'probe.dialog-policy', tab=tab) == human
                try:
                    await self.cdp('Page.handleJavaScriptDialog', accept=True)
                except PageCommandError as error:
                    assert 'A person is controlling this page' in str(error), str(error)
                else:
                    raise AssertionError('Viewer takeover must still reject engine commands')
                assert not any(event.get('method') == 'Page.javascriptDialogOpening' for event in self.events)
            finally:
                assert (await self.request(first, 'probe.remote-control', tab=tab, lease=''))['accepted']
            self.passed('Viewer takeover keeps confirmation with the person despite a live engine connection')

            await self.request(first, 'click', tab=tab, selector='#arm')
            before = (await self.cdp('Runtime.evaluate', expression='loads', returnByValue=True))['result']['value']
            await self.request(other, 'show', tab=sibling)
            await self.cdp('Page.reload')
            await self.dialog()
            assert (await self.request(other, 'read', tab=sibling))['text']
            await self.check_takeover(first, tab, False)
            await self.check_takeover(other, sibling, True)
            await self.cdp('Page.handleJavaScriptDialog', accept=False)
            assert (await self.cdp('Runtime.evaluate', expression='loads', returnByValue=True))['result']['value'] == before
            await self.check_takeover(first, tab, True)
            assert not any(event.get('method') == 'Page.javascriptDialogOpening' for event in self.events), 'Duplicate opening event retained a stale dialog'
            closed = [event for event in self.events if event.get('method') == 'Page.javascriptDialogClosed']
            assert len(closed) == 1 and closed[0]['params']['result'] is False, closed
            self.events.clear()
            self.passed('pending reload confirmation refuses takeover; dismissal restores it and sibling control stays independent')

            await self.cdp('Page.reload')
            await self.dialog()
            await self.check_takeover(first, tab, False)
            await self.cdp('Page.handleJavaScriptDialog', accept=True)
            async def accepted():
                try:
                    value = await self.cdp('Runtime.evaluate', expression='loads', returnByValue=True)
                except PageCommandError as error:
                    if str(error) == 'Page/owner changed; outcome unknown. Not retried.':
                        return False  # Read-only poll raced the accepted reload.
                    raise
                return value.get('result', {}).get('value') == before + 1
            await self.wait(accepted, 10)
            await self.check_takeover(first, tab, True)
            self.passed('accepting the managed beforeunload callback completes reload and restores takeover')

            destination = self.url + 'managed-navigation'
            await self.request(first, 'click', tab=tab, selector='#arm')
            for accept in (False, True):
                # Page.navigate may await the decision before returning. Keep
                # its request in flight while answering on this exact page.
                self.next_id += 1
                await self.ws.send(json.dumps(dict(id=self.next_id, method='Page.navigate', params={'url': destination})))
                await self.dialog()
                await self.check_takeover(first, tab, False)
                await self.cdp('Page.handleJavaScriptDialog', accept=accept)
                await self.loaded(first, tab, destination if accept else url)
                await self.check_takeover(first, tab, True)
            self.passed('managed navigation cancellation retains the page and acceptance leaves it')

            for kind, expression, answer in [
                ('confirm', "confirm('ordinary confirm')", False),
                ('prompt', "prompt('ordinary prompt','seed')", 'answer'),
            ]:
                await self.cdp('Runtime.evaluate', expression=f"setTimeout(()=>window.reply={expression},0);'queued'")
                await self.dialog(kind)
                await self.check_takeover(first, tab, False)
                await self.cdp('Page.handleJavaScriptDialog', accept=kind == 'prompt', promptText='answer')
                assert (await self.cdp('Runtime.evaluate', expression='window.reply', returnByValue=True))['result']['value'] == answer
                await self.check_takeover(first, tab, True)
            self.passed('ordinary managed confirm and prompt keep their existing decisions')

            await self.request(first, 'click', tab=tab, selector='#arm')
            await self.cdp('Page.reload')
            await self.dialog()
            await self.check_takeover(first, tab, False)
        # Disconnect cancels the pending callback; it must not fall back to a
        # native modal or leave the Host unable to close this private page.
        assert (await self.request(other, 'read', tab=sibling))['text']
        await self.check_takeover(first, tab, True)
        await self.request(first, 'close', tab=tab)
        self.passed('disconnect cancels beforeunload and Host shutdown remains available')


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('app', 'engine', 'identity'):
        parser.add_argument(name, type=lambda value: Path(value).resolve())
    args = parser.parse_args()
    upstream_probe.Fixture = BeforeUnloadFixture
    test = BeforeUnload(args)
    await test.run()
    assert test.host.returncode == 0, 'Isolated Host did not exit normally'


if __name__ == '__main__':
    asyncio.run(main())
