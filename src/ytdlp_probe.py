# Loaded by yt-dlp as a plugin (locate.rs): prints the settings ytsprint shares with yt-dlp, then ends yt-dlp.
import json
import os

from yt_dlp.extractor.youtube import YoutubeIE as Y
from yt_dlp.extractor.youtube._base import INNERTUBE_CLIENTS

print('YTSPRINT ' + json.dumps({
    # The web page's player (where ytsprint takes the player id) is in the 5-digit STS family. Its default variant
    # is _DEFAULT_PLAYER_JS_VARIANT_BY_STS_SUFFIX[''] since yt-dlp 2026.12.12 (key: STS digits after the fifth),
    # _DEFAULT_PLAYER_JS_VARIANT_STS_V5 in 2026.12.06 and _DEFAULT_PLAYER_JS_VARIANT before.
    'player_js': Y._PLAYER_JS_VARIANT_MAP[
        (getattr(Y, '_DEFAULT_PLAYER_JS_VARIANT_BY_STS_SUFFIX', None) or {}).get('')
        or getattr(Y, '_DEFAULT_PLAYER_JS_VARIANT_STS_V5', None) or Y._DEFAULT_PLAYER_JS_VARIANT],
    'clients': {
        name: {
            'id': INNERTUBE_CLIENTS[name]['INNERTUBE_CONTEXT_CLIENT_NAME'],
            'client': INNERTUBE_CLIENTS[name]['INNERTUBE_CONTEXT']['client'],
        } for name in ('web', 'web_creator', 'tv_samsung')
    },
}), flush=True)
os._exit(0)
