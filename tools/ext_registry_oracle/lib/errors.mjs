// The error capture of the oracle.
//
// A failed boundary (a denied read, a missing file, a thrown error) is kept
// with everything the runtime knows about it, so a later failure can be
// classified without re-running: the error code, the syscall, the path, the
// permission and the resource are kept next to the name, the message and the
// stack, and the cause chain is captured recursively.
export function captureError(error) {
    if (error === null || error === undefined) return null;
    if (typeof error !== "object") {
        return {name: null, message: String(error), stack: null, code: null, errno: null, syscall: null, path: null, permission: null, resource: null, cause: null};
    }
    const cause = error.cause;
    return {
        name: typeof error.name === "string" ? error.name : null,
        message: typeof error.message === "string" ? error.message : String(error),
        stack: typeof error.stack === "string" ? error.stack : null,
        code: error.code ?? null,
        errno: error.errno ?? null,
        syscall: error.syscall ?? null,
        path: error.path ?? null,
        permission: error.permission ?? null,
        resource: error.resource ?? null,
        cause: cause === undefined ? null : captureError(cause),
    };
}
