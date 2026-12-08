// Construction-only extension import surface; no terminal behavior is claimed.
export class Text {
  constructor(text, paddingX = 0, paddingY = 0) { Object.assign(this,{component:'Text',text,paddingX,paddingY}); }
}
export class Spacer {
  constructor(lines = 1) { Object.assign(this,{component:'Spacer',lines}); }
}
export class Container {
  constructor() { Object.assign(this,{component:'Container',children:[]}); }
  addChild(child) { this.children.push(child); }
}
