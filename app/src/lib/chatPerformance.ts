import { LinhaPerformanceChat } from '../types/domain';
import { formatBRLSemCentavos } from './format';

export type GrupoMetrica = 'Velocidade' | 'Alertas' | 'Distribuição' | 'Volume' | 'Fechamento' | 'Resultado';

export interface MetricaChat {
  chave: string;
  grupo: GrupoMetrica;
  rotulo: string;
  // cabeçalho de coluna
  curto: string;
  ajuda: string;
  valor: (l: LinhaPerformanceChat) => number | null;
  formatar: (v: number) => string;
  // aparece no resumo do cartão (celular)
  principal?: boolean;
}

const inteiro = (v: number) => v.toLocaleString('pt-BR');
const pct = (v: number) => `${Math.round(v)}%`;

export function formatarMinutos(v: number): string {
  if (v < 1) return 'menos de 1 min';
  if (v < 60) return `${v.toLocaleString('pt-BR', { maximumFractionDigits: v < 10 ? 1 : 0 })} min`;
  const h = Math.floor(v / 60);
  const m = Math.round(v % 60);
  return m === 0 ? `${h} h` : `${h} h ${m} min`;
}

const proporcao = (parte: number, total: number) => (total > 0 ? (parte / total) * 100 : null);

export function metricasChat(limiteMin: number, repasseMin: number | null): MetricaChat[] {
  const prazoRepasse = repasseMin != null ? `${repasseMin} min` : 'o prazo';
  return [
    {
      chave: 'noPrazo', grupo: 'Velocidade', rotulo: `Respondido em até ${limiteMin} min`, curto: `Até ${limiteMin} min`, principal: true,
      ajuda: 'Das esperas que a pessoa respondeu, quantas dentro do limite. Só conta minuto com a loja aberta.',
      valor: (l) => proporcao(l.noPrazo, l.respostas), formatar: pct,
    },
    {
      chave: 'primeira', grupo: 'Velocidade', rotulo: '1ª resposta do dia (mediana)', curto: '1ª resposta', principal: true,
      ajuda: 'Tempo até responder o primeiro contato do cliente no dia. Mediana: metade foi mais rápida que isso.',
      valor: (l) => l.primeiraMediana, formatar: formatarMinutos,
    },
    {
      chave: 'medio', grupo: 'Velocidade', rotulo: 'Tempo médio de resposta', curto: 'Tempo médio',
      ajuda: 'Média de todas as esperas respondidas.', valor: (l) => l.tempoMedio, formatar: formatarMinutos,
    },
    {
      chave: 'maior', grupo: 'Velocidade', rotulo: 'Maior espera', curto: 'Maior espera',
      ajuda: 'A resposta que mais demorou no período.', valor: (l) => l.maiorEspera, formatar: formatarMinutos,
    },
    {
      chave: 'alertas', grupo: 'Alertas', rotulo: 'Alertas em conversa própria', curto: 'Alertas', principal: true,
      ajuda: 'Quando o alerta disparou, a conversa já estava com a pessoa. Alerta de conversa sem dono conta só para a loja.',
      valor: (l) => l.alertas, formatar: inteiro,
    },
    {
      chave: 'aposAlerta', grupo: 'Alertas', rotulo: 'Tempo para responder após o alerta', curto: 'Após alerta',
      ajuda: 'Média entre o alerta e a resposta.', valor: (l) => l.aposAlerta, formatar: formatarMinutos,
    },
    {
      chave: 'viraram', grupo: 'Alertas', rotulo: 'Ficaram sem resposta no dia', curto: 'Viraram o dia',
      ajuda: 'O dia acabou e o cliente não foi respondido.', valor: (l) => l.viraramDia, formatar: inteiro,
    },
    {
      chave: 'recebidas', grupo: 'Distribuição', rotulo: 'Conversas recebidas', curto: 'Recebidas',
      ajuda: 'Vieram automaticamente para a pessoa: cliente novo, conversa sem dono, colega que saiu ou repasse.',
      valor: (l) => l.recebidas, formatar: inteiro,
    },
    {
      chave: 'repassadas', grupo: 'Distribuição', rotulo: 'Passaram adiante sem resposta no prazo', curto: 'Repassadas',
      ajuda: `Estavam com a pessoa e foram para um colega porque ninguém respondeu no prazo: ${prazoRepasse} no 1º contato, mais tempo no meio do atendimento.`,
      valor: (l) => l.repassadas, formatar: inteiro,
    },
    {
      chave: 'aproveitamento', grupo: 'Distribuição', rotulo: 'Recebidas que ficaram com a pessoa', curto: 'Ficaram',
      ajuda: 'Das recebidas, quantas não passaram adiante por falta de resposta.',
      valor: (l) => (l.recebidas > 0 ? proporcao(Math.max(l.recebidas - l.repassadas, 0), l.recebidas) : null), formatar: pct,
    },
    {
      chave: 'respostas', grupo: 'Volume', rotulo: 'Esperas respondidas', curto: 'Respostas',
      ajuda: 'Quantas vezes um cliente esperava e a pessoa respondeu.', valor: (l) => l.respostas, formatar: inteiro,
    },
    {
      chave: 'conversas', grupo: 'Volume', rotulo: 'Conversas atendidas', curto: 'Conversas', principal: true,
      ajuda: 'Conversas em que a pessoa enviou ao menos uma mensagem.', valor: (l) => l.conversas, formatar: inteiro,
    },
    {
      chave: 'clientes', grupo: 'Volume', rotulo: 'Clientes do cadastro atendidos', curto: 'Clientes',
      ajuda: 'Clientes distintos, entre as conversas vinculadas ao cadastro.', valor: (l) => l.clientes, formatar: inteiro,
    },
    {
      chave: 'mensagens', grupo: 'Volume', rotulo: 'Mensagens enviadas', curto: 'Mensagens',
      ajuda: 'Texto, áudio, foto e documento. Não inclui as que falharam.', valor: (l) => l.mensagens, formatar: inteiro,
    },
    { chave: 'audios', grupo: 'Volume', rotulo: 'Áudios', curto: 'Áudios', ajuda: 'Áudios enviados.', valor: (l) => l.audios, formatar: inteiro },
    { chave: 'fotos', grupo: 'Volume', rotulo: 'Fotos', curto: 'Fotos', ajuda: 'Fotos enviadas.', valor: (l) => l.fotos, formatar: inteiro },
    { chave: 'documentos', grupo: 'Volume', rotulo: 'Documentos', curto: 'PDFs', ajuda: 'Documentos enviados.', valor: (l) => l.documentos, formatar: inteiro },
    {
      chave: 'assumidas', grupo: 'Fechamento', rotulo: 'Conversas assumidas', curto: 'Assumidas',
      ajuda: 'Assumiu tocando em Assumir ou sendo o primeiro a responder.', valor: (l) => l.assumidas, formatar: inteiro,
    },
    {
      chave: 'resolvidas', grupo: 'Fechamento', rotulo: 'Conversas resolvidas', curto: 'Resolvidas', principal: true,
      ajuda: 'Quantas vezes tocou em Resolvido.', valor: (l) => l.resolvidas, formatar: inteiro,
    },
    {
      chave: 'reabertas', grupo: 'Fechamento', rotulo: 'Reabertas em até 24 h', curto: 'Reabertas',
      ajuda: 'Resolvidas em que o cliente voltou a escrever em até 24 h.', valor: (l) => l.reabertas, formatar: inteiro,
    },
    {
      chave: 'falhas', grupo: 'Fechamento', rotulo: 'Envios com falha', curto: 'Falhas',
      ajuda: 'Mensagens que não saíram e ainda não foram reenviadas.', valor: (l) => l.falhas, formatar: inteiro,
    },
    {
      chave: 'vinculadas', grupo: 'Resultado', rotulo: 'Conversas com cliente do cadastro', curto: 'Com cadastro',
      ajuda: 'Só cliente vinculado ao cadastro entra nas compras.', valor: (l) => proporcao(l.conversasVinculadas, l.conversas), formatar: pct,
    },
    {
      chave: 'compraram', grupo: 'Resultado', rotulo: 'Clientes que compraram em até 48 h', curto: 'Compraram', principal: true,
      ajuda: 'Crédito de quem falou por último com o cliente pelo app antes da compra. Não prova que foi o chat.',
      valor: (l) => l.compraram, formatar: inteiro,
    },
    {
      chave: 'valor', grupo: 'Resultado', rotulo: 'Valor dessas compras', curto: 'Valor',
      ajuda: 'Soma das compras em até 48 h.', valor: (l) => l.valor, formatar: formatBRLSemCentavos,
    },
    {
      chave: 'margem', grupo: 'Resultado', rotulo: 'Margem dessas compras', curto: 'Margem',
      ajuda: 'Venda menos custo médio.', valor: (l) => l.margem, formatar: formatBRLSemCentavos,
    },
  ];
}

export function textoMetrica(m: MetricaChat, l: LinhaPerformanceChat): string {
  const v = m.valor(l);
  return v == null ? '—' : m.formatar(v);
}

export function ordenarLinhas(linhas: LinhaPerformanceChat[], m: MetricaChat, crescente: boolean): LinhaPerformanceChat[] {
  return [...linhas].sort((a, b) => {
    const va = m.valor(a);
    const vb = m.valor(b);
    // sem dado sempre por último, nos dois sentidos
    if (va == null || vb == null) return va == null && vb == null ? a.nome.localeCompare(b.nome) : va == null ? 1 : -1;
    return (crescente ? va - vb : vb - va) || a.nome.localeCompare(b.nome);
  });
}
