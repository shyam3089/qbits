import {normalizePath, type Plugin} from 'vite';
import {compileFile,type CompileFileOptions} from './modules.js';
import { CompileError } from '../language/diagnostics.js';
import { identity, isSource, metadata } from './config.js';
export function languagePlugin(options:CompileFileOptions={}): Plugin {
  const dependencies = new Set<string>();
  return {name: `${identity.languageId}-compiler`, enforce: 'pre',
    handleHotUpdate(context) {
      if (!isSource(context.file) && !context.file.endsWith('.css') && !context.file.endsWith('.html')) return;
      // Other test apps and unrelated files can share the watched project root.
      if (!context.modules.length && !dependencies.has(normalizePath(context.file))) return;
      // A failed parent transform may not yet have registered its dependency
      // edges. Clear cached parent failures as well as successfully loaded children.
      context.server.moduleGraph.invalidateAll();
      // Explicit reload also recovers a page whose initial transform failed.
      context.server.ws.send({type: 'full-reload', path: '*'});
      return [];
    },
    transform(source, id) {
      if (!isSource(id)) return;
      try { return {code: metadata() + compileFile(id.split(/[?#]/, 1)[0],source,path=>{dependencies.add(normalizePath(path));this.addWatchFile(path);},options).code, map: null}; }
      catch (error) {
        if (!(error instanceof CompileError)) throw error;
        const d = error.diagnostic;
        // Vite displays loc.column verbatim. Do not pass a child-file offset:
        // Vite would interpret it against the parent currently being transformed.
        this.error({message: d.message+(error.hint?`\nHint: ${error.hint}`:''), id: d.filename, frame:error.frame, loc: {file: d.filename, line: d.line, column: d.column}});
      }
    }};
}
