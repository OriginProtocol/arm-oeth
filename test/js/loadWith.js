const fs = require("node:fs");
const path = require("node:path");
const Module = require("node:module");
const ts = require("typescript");

// Load the real action/core pricing code with chain and DEX boundaries replaced.
// No tasks are registered globally, and no network requests or transactions are sent.
const loadWith = (relativePath, mocks) => {
  const filename = path.resolve(__dirname, relativePath);
  const mod = new Module(filename, module);
  mod.filename = filename;
  mod.paths = Module._nodeModulePaths(path.dirname(filename));
  const requireOriginal = mod.require.bind(mod);
  mod.require = (name) =>
    Object.hasOwn(mocks, name) ? mocks[name] : requireOriginal(name);
  const source = fs.readFileSync(filename, "utf8");
  mod._compile(
    filename.endsWith(".ts")
      ? ts.transpileModule(source, {
          compilerOptions: {
            module: ts.ModuleKind.CommonJS,
            target: ts.ScriptTarget.ES2022,
          },
        }).outputText
      : source,
    filename,
  );
  return mod.exports;
};

module.exports = loadWith;
