import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { ActivityIndicator, Pressable, StyleSheet, Text, useWindowDimensions, View } from 'react-native';
import { useIsFocused, useNavigation } from '@react-navigation/native';
import { Ionicons } from '@expo/vector-icons';
import { useAuth } from '../context/AuthContext';
import { CalendarioPeriodo } from './CalendarioPeriodo';
import { Card } from './Card';
import { MetricTile } from './MetricTile';
import { repository } from '../data';
import { INTERVALO_RECARGA_MS, ouvirChat } from '../lib/chatNaoLidas';
import { GrupoMetrica, MetricaChat, metricasChat, ordenarLinhas, textoMetrica } from '../lib/chatPerformance';
import { formatDateBR, nomeCurto, todayISO } from '../lib/format';
import { colors } from '../theme/colors';
import { ConversaChat, LinhaPerformanceChat, PerformanceChat } from '../types/domain';

const LARGURA_TABELA = 900;
const GRUPOS: GrupoMetrica[] = ['Velocidade', 'Alertas', 'Distribuição', 'Volume', 'Fechamento', 'Resultado'];
// tiles do topo, na ordem de importância
const TILES = ['noPrazo', 'primeira', 'alertas', 'viraram', 'conversas', 'resolvidas', 'compraram', 'margem'];

type Periodo = 'hoje' | 'semana' | 'mes' | 'custom';

function menosDias(iso: string, dias: number): string {
  const [a, m, d] = iso.split('-').map(Number);
  const data = new Date(a, m - 1, d - dias);
  const p = (n: number) => String(n).padStart(2, '0');
  return `${data.getFullYear()}-${p(data.getMonth() + 1)}-${p(data.getDate())}`;
}

const nomeCliente = (c: ConversaChat) => (c.nomeCliente ? nomeCurto(c.nomeCliente) : c.nomeWhatsapp || 'Cliente');

interface ChatPerformanceProps {
  // mês escolhido no Relatório mensal
  ano: number;
  mes: number;
}

// Seção "WhatsApp" do Relatório mensal. Gestor vê todos; vendedor, o
// próprio resultado e o da loja (o banco garante).
export function ChatPerformance({ ano, mes }: ChatPerformanceProps) {
  const { profile } = useAuth();
  const focado = useIsFocused();
  const navegacao = useNavigation<any>();
  const { width } = useWindowDimensions();
  const emTabela = width >= LARGURA_TABELA;
  const ehGestor = profile?.role === 'gestor';

  const [periodo, setPeriodo] = useState<Periodo>('mes');
  const [custom, setCustom] = useState<{ inicio: string; fim: string } | null>(null);
  const [calendario, setCalendario] = useState(false);
  const [dados, setDados] = useState<PerformanceChat | null>(null);
  const [esperando, setEsperando] = useState<ConversaChat[]>([]);
  const [erro, setErro] = useState<string | null>(null);
  const [carregando, setCarregando] = useState(true);
  const [tentativa, setTentativa] = useState(0);

  const hoje = todayISO();
  const [inicio, fim] = useMemo((): [string, string] => {
    if (periodo === 'custom' && custom) return [custom.inicio, custom.fim];
    if (periodo === 'semana') return [menosDias(hoje, 6), hoje];
    if (periodo === 'hoje') return [hoje, hoje];
    const p = (n: number) => String(n).padStart(2, '0');
    return [`${ano}-${p(mes)}-01`, `${ano}-${p(mes)}-${p(new Date(ano, mes, 0).getDate())}`];
  }, [periodo, custom, hoje, ano, mes]);

  // trocou o mês no relatório: volta a acompanhar ele
  useEffect(() => {
    setPeriodo('mes');
  }, [ano, mes]);

  // troca rápida de período: só a última resposta vale
  useEffect(() => {
    if (!focado) return;
    let vivo = true;
    setCarregando(true);
    repository
      .getPerformanceChat(inicio, fim)
      .then((d) => {
        if (!vivo) return;
        setDados(d);
        setErro(null);
      })
      .catch((e) => vivo && setErro(e instanceof Error ? e.message : 'Tente novamente.'))
      .finally(() => vivo && setCarregando(false));
    return () => {
      vivo = false;
    };
  }, [inicio, fim, focado, tentativa]);

  const carregarEsperando = useCallback(async () => {
    try {
      setEsperando(await repository.getEsperandoChat());
    } catch {
      // o cartão "agora" some; os números do período continuam
    }
  }, []);

  useEffect(() => {
    if (!focado) return;
    carregarEsperando();
    const parar = ouvirChat((mudancas) => {
      if (mudancas.some((m) => m.tipo !== 'mensagem')) carregarEsperando();
    });
    const intervalo = setInterval(carregarEsperando, INTERVALO_RECARGA_MS);
    return () => {
      parar();
      clearInterval(intervalo);
    };
  }, [focado, carregarEsperando]);

  const metricas = useMemo(
    () => metricasChat(dados?.limiteMin ?? 5, dados?.repasseMin ?? null),
    [dados?.limiteMin, dados?.repasseMin]
  );
  const loja = dados?.linhas.find((l) => l.tipo === 'loja') ?? null;
  const minha = dados?.linhas.find((l) => l.chave === profile?.id) ?? null;
  const equipe = useMemo(
    () => (dados?.linhas ?? []).filter((l) => l.tipo !== 'loja'),
    [dados?.linhas]
  );
  const atrasados = esperando.filter((c) => c.atrasada).length;

  const opcoes: { chave: Periodo; rotulo: string }[] = [
    { chave: 'hoje', rotulo: 'Hoje' },
    { chave: 'semana', rotulo: 'Semana (7 dias)' },
    { chave: 'mes', rotulo: 'Mês' },
  ];

  return (
    <View style={styles.bloco}>
      <View style={styles.topo}>
        <Text style={styles.titulo}>💬 Performance no WhatsApp</Text>
        {carregando && <ActivityIndicator size="small" />}
      </View>

      <View style={styles.periodos}>
        {opcoes.map((o) => (
          <Pressable
            key={o.chave}
            style={[styles.chip, periodo === o.chave && styles.chipAtivo]}
            onPress={() => setPeriodo(o.chave)}
          >
            <Text style={[styles.chipTexto, periodo === o.chave && styles.chipTextoAtivo]}>{o.rotulo}</Text>
          </Pressable>
        ))}
        <Pressable
          style={[styles.chip, periodo === 'custom' && styles.chipAtivo]}
          onPress={() => setCalendario(true)}
          accessibilityLabel="Escolher período"
        >
          <Ionicons name="calendar-outline" size={16} color={periodo === 'custom' ? colors.white : colors.textSecondary} />
          {periodo === 'custom' && (
            <Text style={[styles.chipTexto, styles.chipTextoAtivo]}>
              {formatDateBR(inicio)} a {formatDateBR(fim)}
            </Text>
          )}
        </Pressable>
      </View>

      {erro && (
        <View style={styles.erroCaixa}>
          <Text style={styles.erro}>Não foi possível carregar: {erro}</Text>
          <Pressable onPress={() => setTentativa((n) => n + 1)} hitSlop={8}>
            <Text style={styles.verTudoTexto}>Tentar de novo</Text>
          </Pressable>
        </View>
      )}

      <Card>
        <Text style={styles.cardTitulo}>
          Esperando agora: {esperando.length}
          {atrasados > 0 ? ` · ${atrasados} além de ${dados?.limiteMin ?? 5} min` : ''}
        </Text>
        {esperando.length === 0 ? (
          <Text style={styles.vazio}>Nenhum cliente sem resposta.</Text>
        ) : (
          esperando.slice(0, 8).map((c) => (
            <Pressable
              key={c.id}
              style={styles.linhaEspera}
              onPress={() => navegacao.navigate('Chat', { conversaId: c.id, quando: Date.now() })}
            >
              <Text style={styles.esperaNome} numberOfLines={1}>
                {nomeCliente(c)}
              </Text>
              <Text style={styles.esperaQuem} numberOfLines={1}>
                {c.nomeResponsavel ? nomeCurto(c.nomeResponsavel) : 'Sem dono'}
              </Text>
              <Text style={[styles.esperaTempo, c.atrasada && styles.esperaAtrasada]}>
                {c.atrasada ? '⏰ ' : ''}
                {c.esperaMin ?? 0} min
              </Text>
            </Pressable>
          ))
        )}
        {esperando.length > 8 && <Text style={styles.vazio}>e mais {esperando.length - 8}</Text>}
      </Card>

      {dados && loja && (
        <>
          <Text style={styles.secao}>Loja</Text>
          <View style={styles.tiles}>
            {TILES.map((chave) => {
              const m = metricas.find((x) => x.chave === chave)!;
              return (
                <MetricTile
                  key={chave}
                  label={chave === 'alertas' ? `Alertas (${loja.alertasFila} sem dono)` : m.rotulo}
                  value={textoMetrica(m, loja)}
                  style={emTabela ? styles.tilePc : undefined}
                />
              );
            })}
          </View>

          {ehGestor ? (
            <>
              <Text style={styles.secao}>Por vendedor</Text>
              {equipe.length === 0 ? (
                <Card>
                  <Text style={styles.vazio}>Ninguém respondeu pelo app neste período.</Text>
                </Card>
              ) : emTabela ? (
                <Tabela linhas={equipe} metricas={metricas} />
              ) : (
                ordenarLinhas(equipe, metricas[0], false).map((l) => (
                  <CartaoPessoa key={l.chave} linha={l} loja={null} metricas={metricas} />
                ))
              )}
            </>
          ) : (
            <>
              <Text style={styles.secao}>Seu resultado</Text>
              {minha ? (
                <CartaoPessoa linha={minha} loja={loja} metricas={metricas} abertoInicial />
              ) : (
                <Card>
                  <Text style={styles.vazio}>Você ainda não respondeu pelo app neste período.</Text>
                </Card>
              )}
            </>
          )}

          <HorasPico horas={dados.horas} />

          <Text style={styles.nota}>
            O crédito é de quem respondeu. Tempos contam só com a loja aberta. Conversas marcadas como “Não é
            atendimento” ficam fora. Respostas pelo celular da loja não têm autor.
            {dados.gravandoDesde ? ` Esperas gravadas desde ${formatDateBR(dados.gravandoDesde.slice(0, 10))}.` : ''}
          </Text>
        </>
      )}

      <CalendarioPeriodo
        visible={calendario}
        onClose={() => setCalendario(false)}
        onConfirmar={(i, f) => {
          setCustom({ inicio: i, fim: f });
          setPeriodo('custom');
        }}
      />
    </View>
  );
}

// ---------- PC: tabela por grupo, ordena ao tocar no cabeçalho ----------
function Tabela({ linhas, metricas }: { linhas: LinhaPerformanceChat[]; metricas: MetricaChat[] }) {
  const [grupo, setGrupo] = useState<GrupoMetrica>('Velocidade');
  const [ordem, setOrdem] = useState<{ chave: string; crescente: boolean }>({ chave: 'noPrazo', crescente: false });
  const colunas = metricas.filter((m) => m.grupo === grupo);
  const metricaOrdem = colunas.find((m) => m.chave === ordem.chave) ?? colunas[0];
  const ordenadas = ordenarLinhas(linhas, metricaOrdem, metricaOrdem.chave === ordem.chave && ordem.crescente);

  return (
    <Card>
      <View style={styles.periodos}>
        {GRUPOS.map((g) => (
          <Pressable key={g} style={[styles.chip, g === grupo && styles.chipAtivo]} onPress={() => setGrupo(g)}>
            <Text style={[styles.chipTexto, g === grupo && styles.chipTextoAtivo]}>{g}</Text>
          </Pressable>
        ))}
      </View>
      <View style={[styles.linhaTabela, styles.cabecalhoTabela]}>
        <Text style={[styles.celulaNome, styles.cabecalhoTexto, styles.cabecalhoNome]}>Vendedor</Text>
        {colunas.map((m) => {
          const ativa = m.chave === metricaOrdem.chave;
          return (
            <Pressable
              key={m.chave}
              style={styles.celula}
              onPress={() => setOrdem({ chave: m.chave, crescente: ativa ? !ordem.crescente : false })}
              accessibilityLabel={`Ordenar por ${m.rotulo}. ${m.ajuda}`}
              {...({ title: m.ajuda } as object)}
            >
              <Text style={[styles.cabecalhoTexto, ativa && styles.cabecalhoAtivo]} numberOfLines={2}>
                {m.curto}
                {ativa ? (ordem.crescente && m.chave === ordem.chave ? ' ↑' : ' ↓') : ''}
              </Text>
            </Pressable>
          );
        })}
      </View>
      {ordenadas.map((l) => (
        <View key={l.chave} style={styles.linhaTabela}>
          <Text style={styles.celulaNome} numberOfLines={1}>
            {l.tipo === 'celular' ? l.nome : nomeCurto(l.nome)}
          </Text>
          {colunas.map((m) => (
            <View key={m.chave} style={styles.celula}>
              <Text style={styles.celulaTexto}>{textoMetrica(m, l)}</Text>
            </View>
          ))}
        </View>
      ))}
      <View style={styles.ajudas}>
        {colunas.map((m) => (
          <Text key={m.chave} style={styles.ajuda}>
            <Text style={styles.ajudaForte}>{m.curto}:</Text> {m.ajuda}
          </Text>
        ))}
      </View>
    </Card>
  );
}

// ---------- Celular (e a visão do vendedor): cartão que expande ----------
interface CartaoPessoaProps {
  linha: LinhaPerformanceChat;
  // com a loja, mostra a comparação ao lado
  loja: LinhaPerformanceChat | null;
  metricas: MetricaChat[];
  abertoInicial?: boolean;
}

function CartaoPessoa({ linha, loja, metricas, abertoInicial = false }: CartaoPessoaProps) {
  const [aberto, setAberto] = useState(abertoInicial);
  // "Alertas" da loja somam a fila: comparar com a pessoa seria injusto
  const comparavel = (m: MetricaChat) =>
    loja != null && ['noPrazo', 'primeira', 'medio', 'aposAlerta', 'vinculadas'].includes(m.chave);
  const item = (m: MetricaChat) => (
    <View key={m.chave} style={styles.itemMetrica}>
      <Text style={styles.itemRotulo}>{m.rotulo}</Text>
      <View style={styles.itemValores}>
        <Text style={styles.itemValor}>{textoMetrica(m, linha)}</Text>
        {comparavel(m) && <Text style={styles.itemLoja}>loja {textoMetrica(m, loja!)}</Text>}
      </View>
    </View>
  );
  return (
    <Card>
      <Text style={styles.cardTitulo}>{linha.tipo === 'celular' ? linha.nome : nomeCurto(linha.nome)}</Text>
      {aberto
        ? GRUPOS.map((g) => (
            <View key={g}>
              <Text style={styles.grupo}>{g}</Text>
              {metricas.filter((m) => m.grupo === g).map(item)}
            </View>
          ))
        : metricas.filter((m) => m.principal).map(item)}
      <Pressable style={styles.verTudo} onPress={() => setAberto((a) => !a)} hitSlop={6}>
        <Text style={styles.verTudoTexto}>{aberto ? 'Ver menos' : 'Ver tudo'}</Text>
      </Pressable>
    </Card>
  );
}

// ---------- Horários de pico (uma série só: sem legenda) ----------
const ALTURA_BARRAS = 110;

function HorasPico({ horas }: { horas: number[] }) {
  const [selecionada, setSelecionada] = useState<number | null>(null);
  const [emNumeros, setEmNumeros] = useState(false);
  const maximo = Math.max(...horas, 0);
  // da abertura ao fechamento; fora disso só se houver movimento
  const visiveis = horas.map((n, h) => ({ h, n })).filter((x) => (x.h >= 7 && x.h <= 21) || x.n > 0);
  const pico = horas.indexOf(maximo);
  const destaque = selecionada ?? pico;

  return (
    <Card>
      <View style={styles.topo}>
        <Text style={styles.cardTitulo}>Mensagens recebidas por hora</Text>
        {maximo > 0 && (
          <Pressable onPress={() => setEmNumeros((v) => !v)} hitSlop={8}>
            <Text style={styles.verTudoTexto}>{emNumeros ? 'Ver gráfico' : 'Ver números'}</Text>
          </Pressable>
        )}
      </View>
      {maximo === 0 ? (
        <Text style={styles.vazio}>Nenhuma mensagem recebida neste período.</Text>
      ) : emNumeros ? (
        visiveis.map(({ h, n }) => (
          <View key={h} style={styles.itemMetrica}>
            <Text style={styles.itemRotulo}>
              {h}h às {h + 1}h
            </Text>
            <Text style={styles.itemValor}>{n}</Text>
          </View>
        ))
      ) : (
        <>
          <Text style={styles.leitura}>
            {selecionada == null ? 'Pico: ' : ''}
            {destaque}h às {destaque + 1}h · {horas[destaque]} {horas[destaque] === 1 ? 'mensagem' : 'mensagens'}
          </Text>
          <View style={styles.barras}>
            {visiveis.map(({ h, n }) => (
              <Pressable
                key={h}
                style={styles.barraAlvo}
                onPress={() => setSelecionada((s) => (s === h ? null : h))}
                onHoverIn={() => setSelecionada(h)}
                onHoverOut={() => setSelecionada(null)}
                accessibilityLabel={`${h}h às ${h + 1}h: ${n} mensagens`}
              >
                <View
                  style={[
                    styles.barra,
                    { height: n === 0 ? 0 : Math.max(3, (n / maximo) * ALTURA_BARRAS) },
                    selecionada != null && selecionada !== h && styles.barraApagada,
                  ]}
                />
              </Pressable>
            ))}
          </View>
          <View style={styles.eixo}>
            {visiveis.map(({ h }, i) => (
              <Text key={h} style={styles.eixoTexto}>
                {i % 3 === 0 ? `${h}h` : ''}
              </Text>
            ))}
          </View>
        </>
      )}
    </Card>
  );
}

const styles = StyleSheet.create({
  bloco: { marginTop: 24, paddingTop: 20, borderTopWidth: 1, borderTopColor: colors.border },
  topo: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between', gap: 10 },
  titulo: { fontSize: 20, fontWeight: '700', color: colors.textPrimary },
  periodos: { flexDirection: 'row', flexWrap: 'wrap', gap: 8, marginVertical: 12 },
  chip: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    paddingHorizontal: 12,
    paddingVertical: 7,
    borderRadius: 999,
    borderWidth: 1,
    borderColor: colors.border,
    backgroundColor: colors.white,
  },
  chipAtivo: { backgroundColor: colors.navy, borderColor: colors.navy },
  chipTexto: { fontSize: 13, fontWeight: '600', color: colors.textSecondary },
  chipTextoAtivo: { color: colors.white },
  erroCaixa: { backgroundColor: '#FEF2F2', padding: 10, borderRadius: 8, marginBottom: 12, gap: 6 },
  erro: { color: '#991B1B', fontSize: 13 },
  cardTitulo: { fontSize: 15, fontWeight: '700', color: colors.textPrimary, marginBottom: 6, flexShrink: 1 },
  secao: { fontSize: 14, fontWeight: '700', color: colors.textSecondary, marginTop: 8, marginBottom: 8 },
  vazio: { fontSize: 13, color: colors.textSecondary },
  nota: { fontSize: 12, lineHeight: 17, color: colors.textSecondary, marginTop: 4 },
  linhaEspera: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 10,
    paddingVertical: 8,
    borderTopWidth: StyleSheet.hairlineWidth,
    borderTopColor: colors.border,
  },
  esperaNome: { flex: 2, fontSize: 14, fontWeight: '600', color: colors.textPrimary },
  esperaQuem: { flex: 1, fontSize: 13, color: colors.textSecondary },
  esperaTempo: { minWidth: 70, textAlign: 'right', fontSize: 13, fontWeight: '600', color: colors.textSecondary },
  esperaAtrasada: { color: '#B91C1C', fontWeight: '700' },
  tiles: { flexDirection: 'row', flexWrap: 'wrap', justifyContent: 'space-between' },
  tilePc: { width: '24%' },
  linhaTabela: {
    flexDirection: 'row',
    alignItems: 'center',
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderBottomColor: colors.border,
  },
  cabecalhoTabela: { borderBottomWidth: 1 },
  celulaNome: { width: 170, fontSize: 14, fontWeight: '600', color: colors.textPrimary, paddingVertical: 10 },
  celula: { flex: 1, paddingVertical: 10, paddingHorizontal: 6, alignItems: 'flex-end' },
  celulaTexto: { fontSize: 14, color: colors.textPrimary, textAlign: 'right' },
  cabecalhoTexto: { fontSize: 12, fontWeight: '600', color: colors.textSecondary, textAlign: 'right' },
  cabecalhoNome: { textAlign: 'left' },
  cabecalhoAtivo: { color: colors.navy },
  ajudas: { marginTop: 12, gap: 3 },
  ajuda: { fontSize: 12, lineHeight: 17, color: colors.textSecondary },
  ajudaForte: { fontWeight: '700' },
  grupo: { fontSize: 12, fontWeight: '700', color: colors.navyLight, marginTop: 10, marginBottom: 2 },
  itemMetrica: {
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: 12,
    paddingVertical: 6,
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderBottomColor: colors.border,
  },
  itemRotulo: { flex: 1, fontSize: 13, color: colors.textSecondary },
  itemValores: { alignItems: 'flex-end' },
  itemValor: { fontSize: 14, fontWeight: '700', color: colors.textPrimary },
  itemLoja: { fontSize: 11, color: colors.textSecondary },
  verTudo: { alignSelf: 'flex-start', paddingTop: 10 },
  verTudoTexto: { color: colors.navy, fontWeight: '700', fontSize: 13 },
  leitura: { fontSize: 13, color: colors.textSecondary, marginBottom: 8 },
  barras: {
    flexDirection: 'row',
    alignItems: 'flex-end',
    height: ALTURA_BARRAS,
    gap: 2,
    borderBottomWidth: 1,
    borderBottomColor: colors.border,
  },
  barraAlvo: { flex: 1, height: '100%', justifyContent: 'flex-end', alignItems: 'center' },
  barra: { width: '100%', maxWidth: 24, backgroundColor: colors.navyLight, borderTopLeftRadius: 4, borderTopRightRadius: 4 },
  barraApagada: { opacity: 0.35 },
  eixo: { flexDirection: 'row', gap: 2, marginTop: 4 },
  eixoTexto: { flex: 1, fontSize: 10, color: colors.textSecondary, textAlign: 'center' },
});
