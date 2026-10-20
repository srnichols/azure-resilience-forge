(() => {
    // Forge keyboard shortcut hub — raises DotNet callbacks for global hotkeys.
    window.forgeShortcuts = {
        _dotnet: null,
        _gPressed: false,
        _gTimer: null,
        clearStaleTheme() {
            // Remove any persisted FluentDesignTheme value left behind by
            // earlier builds that used StorageName="forge-theme". This
            // prevents a previously-loaded partner accent from sticking
            // on the neutral default brand.
            try { localStorage.removeItem('forge-theme'); } catch { /* ignore */ }
        },
        register(dotNetRef) {
            this._dotnet = dotNetRef;
            document.addEventListener('keydown', this._handler, true);
            // Restore density preference on first attach.
            try {
                const saved = localStorage.getItem('forge.density');
                if (saved === 'compact') document.body.classList.add('forge-density-compact');
            } catch { /* localStorage may be unavailable */ }
        },
        unregister() {
            document.removeEventListener('keydown', this._handler, true);
            this._dotnet = null;
        },
        setDensity(mode) {
            const body = document.body;
            if (mode === 'compact') body.classList.add('forge-density-compact');
            else body.classList.remove('forge-density-compact');
            try { localStorage.setItem('forge.density', mode); } catch { /* ignore */ }
        },
        getDensity() {
            try { return localStorage.getItem('forge.density') || 'comfortable'; }
            catch { return 'comfortable'; }
        },
        _handler: (e) => {
            const self = window.forgeShortcuts;
            if (!self._dotnet) return;

            // Ignore when typing in inputs (except for Ctrl+K)
            const tag = (e.target && e.target.tagName) || '';
            const isTyping = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' ||
                             (e.target && e.target.isContentEditable);

            // Ctrl+K or Cmd+K — command palette (always listen)
            if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
                e.preventDefault();
                self._dotnet.invokeMethodAsync('OnShortcut', 'palette');
                return;
            }

            if (isTyping) return;

            // ? — show help
            if (e.key === '?' && !e.ctrlKey && !e.metaKey && !e.altKey) {
                e.preventDefault();
                self._dotnet.invokeMethodAsync('OnShortcut', 'help');
                return;
            }

            // g-prefix navigation: g then c (cells), g d (dashboard), etc.
            if (!e.ctrlKey && !e.metaKey && !e.altKey) {
                if (self._gPressed) {
                    self._gPressed = false;
                    clearTimeout(self._gTimer);
                    const route = {
                        'd': '/',
                        'c': '/cells',
                        'u': '/customers',
                        'o': '/operations',
                        'r': '/dr-reports',
                        'i': '/infrastructure',
                        'p': '/plugins',
                        'a': '/agents',
                        'm': '/memory',
                    }[e.key.toLowerCase()];
                    if (route) {
                        e.preventDefault();
                        self._dotnet.invokeMethodAsync('OnShortcut', 'nav:' + route);
                    }
                    return;
                }
                if (e.key.toLowerCase() === 'g') {
                    self._gPressed = true;
                    self._gTimer = setTimeout(() => { self._gPressed = false; }, 1200);
                }
            }
        }
    };
})();
