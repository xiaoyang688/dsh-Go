import { readFileSync } from 'node:fs';
import vm from 'node:vm';

// Run the real ArkTS adapter. Only the device service and SysCap are substituted.
export function taskLiveViewModule(ts, manager) {
  const path = new URL('../../../app/ohos/entry/src/main/ets/plugins/TaskLiveView.ets', import.meta.url);
  const { outputText } = ts.transpileModule(readFileSync(path, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS,
  } });
  const exports = {};
  vm.runInNewContext(outputText, { exports, canIUse: () => !!manager, require(name) {
    if (name === './HmsLiveViewKit') return { liveViewManager: manager };
    throw new Error('Unexpected Live View runtime import ' + name);
  } });
  return exports;
}
