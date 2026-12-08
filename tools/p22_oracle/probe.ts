// Only an export bridge at Pi's host boundary. The installed module is not transformed.
import * as gate from "../../.parity-notes/plugins/npm/pi-apply-patch/src/gate.ts";
export default function probe(pi: any) {
  pi.events.emit("p22:gate", gate);
}
