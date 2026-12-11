// Reconcile in place rather than detach every row (which also drops keyboard focus).
export function reconcileRows(body, nodes) {
  const document = body.ownerDocument;
  const scroll = [body, document.scrollingElement].filter(Boolean).map(node => [node, node.scrollTop, node.scrollLeft]);
  const focused = document.activeElement;
  const row = focused?.closest?.('article[data-id]');
  const controls = 'button,input,select';
  const focusIndex = row ? [...row.querySelectorAll(controls)].indexOf(focused) : -1;
  const keep = new Set(nodes);
  for (const child of [...body.children]) if (!keep.has(child)) child.remove();
  nodes.forEach((node, index) => {
    if (body.children[index] !== node) body.insertBefore(node, body.children[index] ?? null);
  });
  if (row && focusIndex >= 0 && document.activeElement !== focused) {
    const replacement = nodes.find(node => node.dataset?.id === row.dataset.id);
    replacement?.querySelectorAll(controls)[focusIndex]?.focus({ preventScroll: true });
  }
  for (const [node, top, left] of scroll) {
    if (Number.isFinite(top)) node.scrollTop = top;
    if (Number.isFinite(left)) node.scrollLeft = left;
  }
}
