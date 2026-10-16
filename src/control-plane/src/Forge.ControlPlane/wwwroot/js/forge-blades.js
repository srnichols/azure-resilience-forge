(() => {
    // The modal behaviour of the blade layer, which markup alone can't give it. While a blade is open the page behind
    // is inert (Tab can't leave the blade and a screen reader doesn't read the page behind it), focus is in the top
    // blade, Escape closes it, and when the last blade closes focus goes back to whatever had it before.
    const state = { opener: null, overlay: null, onKeyDown: null };

    const pageBehind = () => document.querySelector('.forge-app-layout');

    const focusTop = (overlay) => {
        const blades = overlay.querySelectorAll('.forge-blade');
        const top = blades[blades.length - 1];
        if (top) top.focus();
    };

    window.forgeBlades = {
        open(overlay, dotnet) {
            state.opener = document.activeElement;
            state.overlay = overlay;
            // Listening on the overlay, not the document, keeps Escape inside a dialog, a drawer or the command
            // palette with them. The listener runs before the controls inside the blade do (the capture phase), so it
            // sees whether a dropdown's list is open when the key is pressed: that Escape is the dropdown's, to close
            // its list (it doesn't say so by preventing the default), and the blade stays until the next one.
            state.onKeyDown = (e) => {
                if (e.key !== 'Escape' || e.defaultPrevented) return;
                if (overlay.querySelector('[aria-haspopup][aria-expanded="true"]')) return;
                e.preventDefault();
                dotnet.invokeMethodAsync('CloseTop');
            };
            overlay.addEventListener('keydown', state.onKeyDown, true);
            pageBehind()?.setAttribute('inert', '');
            focusTop(overlay);
        },
        focusTop() {
            if (state.overlay) focusTop(state.overlay);
        },
        close() {
            if (state.overlay && state.onKeyDown) state.overlay.removeEventListener('keydown', state.onKeyDown, true);
            pageBehind()?.removeAttribute('inert');
            const opener = state.opener;
            state.opener = null;
            state.overlay = null;
            state.onKeyDown = null;
            if (opener && opener.isConnected) opener.focus();
        }
    };
})();
