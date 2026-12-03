import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

export default class ScreenshotNoFlash extends Extension {
    enable() {
        const service = Main.shellDBusService?._screenshotService;
        if (!service?.ScreenshotAsync)
            throw new Error('Shell screenshot service not found');

        this._service = service;
        this._original = service.ScreenshotAsync;
        service.ScreenshotAsync = (params, invocation) => {
            const [includeCursor, , filename] = params;
            return this._original.call(service, [includeCursor, false, filename], invocation);
        };
    }

    disable() {
        if (this._service && this._original)
            this._service.ScreenshotAsync = this._original;
        this._service = null;
        this._original = null;
    }
}
