import type { CapaPdf } from './capaPdf';

export type { CapaPdf };

// Navegador (PC do balcão): pdf.js desenha a 1ª página num canvas. A
// biblioteca só é baixada quando alguém escolhe um PDF; o arquivo em si
// não sai do computador. Versão fixa + integridade (SRI): CDN adulterada
// não roda. isEvalSupported: false fecha a falha CVE-2024-4367 dessa versão.
const VERSAO = '3.11.174';
const BASE = `https://cdnjs.cloudflare.com/ajax/libs/pdf.js/${VERSAO}`;
const INTEGRIDADE = 'sha384-/1qUCSGwTur9vjf/z9lmu/eCUYbpOTgSjmpbMQZ1/CtX2v/WcAIKqRv+U1DUCG6e';
// largura da imagem da capa, em pixels
const LARGURA = 720;

let biblioteca: Promise<any> | null = null;

function carregarPdfJs(): Promise<any> {
  biblioteca ??= new Promise((ok, falha) => {
    const pronta = (window as any).pdfjsLib;
    if (pronta) return ok(pronta);
    const script = document.createElement('script');
    script.src = `${BASE}/pdf.min.js`;
    script.integrity = INTEGRIDADE;
    script.crossOrigin = 'anonymous';
    script.onload = () => {
      const lib = (window as any).pdfjsLib;
      if (!lib) return falha(new Error('pdf.js não carregou.'));
      lib.GlobalWorkerOptions.workerSrc = `${BASE}/pdf.worker.min.js`;
      ok(lib);
    };
    script.onerror = () => falha(new Error('Sem acesso ao leitor de PDF.'));
    document.head.appendChild(script);
  }).catch((erro) => {
    biblioteca = null; // sem internet agora: tenta de novo no próximo PDF
    throw erro;
  });
  return biblioteca;
}

export function suportaCapaPdf(): boolean {
  return true;
}

// null = não deu (PDF com senha, corrompido, sem internet): fica o ícone.
export async function gerarCapaPdf(uri: string): Promise<CapaPdf | null> {
  const lib = await carregarPdfJs();
  const documento = await lib.getDocument({ url: uri, isEvalSupported: false }).promise;
  try {
    const pagina = await documento.getPage(1);
    const original = pagina.getViewport({ scale: 1 });
    const vista = pagina.getViewport({ scale: LARGURA / original.width });
    const canvas = document.createElement('canvas');
    canvas.width = Math.round(vista.width);
    canvas.height = Math.round(vista.height);
    const contexto = canvas.getContext('2d');
    if (!contexto) return null;
    contexto.fillStyle = '#FFFFFF';
    contexto.fillRect(0, 0, canvas.width, canvas.height);
    await pagina.render({ canvasContext: contexto, viewport: vista }).promise;
    return {
      uri: canvas.toDataURL('image/jpeg', 0.85),
      largura: canvas.width,
      altura: canvas.height,
      paginas: documento.numPages,
    };
  } finally {
    documento.destroy();
  }
}
