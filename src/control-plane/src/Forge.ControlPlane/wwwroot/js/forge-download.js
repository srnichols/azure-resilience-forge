// Saves a file the server streams to the browser. Blazor's documented download pattern
// (DotNetStreamReference): CsvExportButton passes the file's bytes, and this hands them to the
// browser's download through a temporary object URL, which is released once the download starts.
window.forgeDownload = {
    async saveFile(fileName, contentType, contentStreamReference) {
        const buffer = await contentStreamReference.arrayBuffer();
        const url = URL.createObjectURL(new Blob([buffer], { type: contentType }));
        const link = document.createElement('a');
        link.href = url;
        link.download = fileName;
        link.click();
        link.remove();
        URL.revokeObjectURL(url);
    }
};
