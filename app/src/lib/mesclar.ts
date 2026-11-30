// Reaproveita o objeto antigo quando nada mudou, pra lista memoizada não
// redesenhar linha à toa a cada recarga.
export function reaproveitar<T extends { id: string }>(antigas: T[], novas: T[]): T[] {
  const porId = new Map(antigas.map((a) => [a.id, a]));
  return novas.map((n) => {
    const a = porId.get(n.id);
    if (!a) return n;
    const chaves = Object.keys(n) as (keyof T)[];
    return chaves.every((k) => a[k] === n[k]) ? a : n;
  });
}

// Troca/insere as alteradas e tira as removidas, mantendo o resto igual.
export function aplicar<T extends { id: string }>(
  antigas: T[],
  alteradas: T[],
  removidas: string[],
  ordenar: (a: T, b: T) => number
): T[] {
  const fora = new Set(removidas);
  const porId = new Map(antigas.filter((a) => !fora.has(a.id)).map((a) => [a.id, a]));
  reaproveitar(antigas, alteradas).forEach((n) => porId.set(n.id, n));
  return [...porId.values()].sort(ordenar);
}
