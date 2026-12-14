/** Deterministic force layout for topics, Wiki pages, and references. */
export function layoutKnowledgeNetwork<T extends { id: string; kind: string }>(
  items: T[],
  links: string[][],
  width: number,
  height: number,
) {
  const nodes = items.map((item, index) => {
    const angle = index * 2.399963229728653;
    const radius =
      Math.min(width, height) *
      (items.length > 250
        ? 0.45 * Math.sqrt((index + 1) / items.length)
        : item.kind === "page"
          ? 0.37
          : 0.2);
    return {
      ...item,
      x: width / 2 + Math.cos(angle) * radius,
      y: height / 2 + Math.sin(angle) * radius,
    };
  });
  if (!nodes.length) return nodes;
  const indices = new Map(nodes.map((node, index) => [node.id, index]));
  const edges = links
    .map(([from, to]) => [indices.get(from), indices.get(to)])
    .filter(
      (edge): edge is [number, number] =>
        edge[0] !== undefined && edge[1] !== undefined,
    );
  const spacing = Math.sqrt((width * height) / nodes.length) * 0.66;
  // Limit pairwise repulsion work as the number of pages grows.
  const iterations = Math.min(
    180,
    Math.floor(1_500_000 / (nodes.length * nodes.length)),
  );
  for (let step = 0; step < iterations; step++) {
    const delta = nodes.map(() => ({ x: 0, y: 0 }));
    for (let a = 0; a < nodes.length; a++)
      for (let b = a + 1; b < nodes.length; b++) {
        const dx = nodes[a].x - nodes[b].x || 0.1,
          dy = nodes[a].y - nodes[b].y || 0.1,
          distance = Math.max(1, Math.hypot(dx, dy));
        const primary = nodes[a].kind !== "page" && nodes[b].kind !== "page";
        const force =
          ((spacing * spacing) / distance) * (primary ? 1.6 : 1) +
          Math.max(0, (primary ? 64 : 28) - distance) * 4;
        const x = (dx / distance) * force,
          y = (dy / distance) * force;
        delta[a].x += x;
        delta[a].y += y;
        delta[b].x -= x;
        delta[b].y -= y;
      }
    for (const [a, b] of edges) {
      const dx = nodes[a].x - nodes[b].x,
        dy = nodes[a].y - nodes[b].y,
        distance = Math.max(1, Math.hypot(dx, dy));
      const force = ((distance * distance) / spacing) * 0.16;
      const x = (dx / distance) * force,
        y = (dy / distance) * force;
      delta[a].x -= x;
      delta[a].y -= y;
      delta[b].x += x;
      delta[b].y += y;
    }
    const temperature = 8 * (1 - step / iterations) + 0.15;
    nodes.forEach((node, index) => {
      const vector = delta[index];
      vector.x += (width / 2 - node.x) * 0.15;
      vector.y += (height / 2 - node.y) * 0.15;
      const length = Math.max(1, Math.hypot(vector.x, vector.y));
      node.x += (vector.x / length) * Math.min(temperature, length);
      node.y += (vector.y / length) * Math.min(temperature, length);
      const pad = node.kind === "page" ? 20 : 42;
      node.x = Math.max(pad, Math.min(width - pad, node.x));
      node.y = Math.max(pad, Math.min(height - pad - 6, node.y));
    });
  }
  return nodes.map((node) => ({
    ...node,
    x: (node.x / width) * 100,
    y: (node.y / height) * 100,
  }));
}
