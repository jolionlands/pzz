export default (pi: any) => {
  const off = pi.events.on("oracle", (data: any) => pi.appendEntry("bus-first", data));
  pi.events.on("oracle", (data: any) => pi.appendEntry("bus-second", data));
  pi.registerCommand("bus", { handler: () => { pi.events.emit("oracle", { n: 1 }); off(); pi.events.emit("oracle", { n: 2 }); } });
};
