import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ActivityIndicator,
  KeyboardAvoidingView,
  Modal,
  Platform,
  Pressable,
  ScrollView,
  StyleSheet,
  Text,
  TextInput,
  useWindowDimensions,
  View,
} from 'react-native';
import AsyncStorage from '@react-native-async-storage/async-storage';
import { Ionicons } from '@expo/vector-icons';
import { useAuth } from '../context/AuthContext';
import { repository } from '../data';
import { colors } from '../theme/colors';
import { alertar, confirmar } from '../lib/alert';
import { formatBRL, formatDateBR, parseDecimalBR } from '../lib/format';
import { agruparParaCartazetes } from '../lib/cartazetes';
import { gerarHtmlPreviaCartaz, PREVIA_PROPORCAO } from '../lib/cartazHtml';
import { MAX_REGRAS_ATIVAS, rodarAgente, rotuloFerramenta, salvarProposta } from '../lib/agenteKits';
import {
  calcularKit,
  campanhaProdutoDe,
  descricaoKitRascunho,
  KitRascunho,
  kitMultiDe,
  RascunhoCampanha,
  rascunhoVazio,
} from '../lib/kitsRascunho';
import { MensagemAgente, ProdutoComVenda, RegraAgente } from '../types/domain';

// Conversa + rascunho ficam guardados no aparelho: recarregar a página
// no meio da montagem não perde o trabalho.
const CHAVE_SESSAO = 'farmapp.agenteKits.sessao.v1';
const PISO_PADRAO = 20;

interface Sessao {
  historico: MensagemAgente[];
  rascunho: RascunhoCampanha;
  piso: number;
}

const BOAS_VINDAS =
  'Oi! Me diga que promoção você quer montar — por exemplo "10 produtos de perfumaria com desconto entre 10 e 25%", ' +
  '"protetor solar por R$ 49,90", "um leve 3 pague 2 de fralda" ou "combos de higiene pra essa semana". ' +
  'Eu busco os produtos, calculo preço e margem (sem passar do piso) e, quando você aprovar, salvo como proposta em Campanhas.';

const LARGURA_PREVIA = 200;

function PreviaKit({ kit, rascunho }: { kit: KitRascunho; rascunho: RascunhoCampanha }) {
  const html = useMemo(() => {
    if (kit.tipo === 'combo') return gerarHtmlPreviaCartaz({ kit: kitMultiDe(kit, rascunho) }, LARGURA_PREVIA);
    const [grupo] = agruparParaCartazetes([campanhaProdutoDe(kit, rascunho)]);
    return grupo ? gerarHtmlPreviaCartaz({ grupo }, LARGURA_PREVIA) : '';
  }, [kit, rascunho]);
  if (Platform.OS !== 'web' || !html) return null;
  return (
    <iframe
      title={`Prévia do cartaz ${kit.id}`}
      srcDoc={html}
      style={{
        width: LARGURA_PREVIA,
        height: Math.round(LARGURA_PREVIA * PREVIA_PROPORCAO),
        border: 'none',
        borderRadius: 8,
        background: '#fff',
        boxShadow: '0 1px 4px rgba(0,0,0,0.15)',
        marginTop: 10,
      }}
    />
  );
}

function CardKit({
  kit,
  rascunho,
  piso,
  onRemover,
}: {
  kit: KitRascunho;
  rascunho: RascunhoCampanha;
  piso: number;
  onRemover: (id: string) => void;
}) {
  const c = calcularKit(kit, piso);
  const abaixoDoPiso = c.margemPct < piso - 0.005;
  const semEstoque = kit.produtos.filter((p) => p.estoque <= 0);
  return (
    <View style={styles.cardKit}>
      <View style={styles.linhaTopoKit}>
        <Text style={[styles.kitId, kit.tipo === 'unitario' && styles.kitIdPromocao]}>{kit.id}</Text>
        <Text style={styles.kitNome} numberOfLines={2}>
          {kit.nomeCartaz || kit.produtos.map((p) => p.nome).join(' + ')}
        </Text>
        <Pressable onPress={() => onRemover(kit.id)} hitSlop={8}>
          <Ionicons name="trash-outline" size={18} color={colors.red} />
        </Pressable>
      </View>
      <Text style={styles.kitOferta}>{descricaoKitRascunho(kit, rascunho)}</Text>
      <Text style={styles.kitLinha}>
        {kit.tipo === 'unitario'
          ? `${kit.produtos[0]?.nome} (${kit.produtos[0]?.codigo})`
          : kit.produtos.map((p) => `${p.quantidade}x ${p.nome} (${p.codigo})`).join(' + ')}
      </Text>
      <Text style={styles.kitLinha}>
        De {formatBRL(c.precoNormal)} por {formatBRL(c.precoKit)} · {c.descontoPct.toLocaleString('pt-BR')}% off
      </Text>
      <Text style={[styles.kitMargem, abaixoDoPiso && styles.kitMargemRuim]}>
        Custo {formatBRL(c.custo)} · lucro {formatBRL(c.lucro)} · margem {c.margemPct.toLocaleString('pt-BR')}%
        {abaixoDoPiso ? ` (abaixo do piso de ${piso}%)` : ''}
      </Text>
      {semEstoque.length > 0 && (
        <Text style={styles.kitAviso}>Sem estoque: {semEstoque.map((p) => p.nome).join(', ')}</Text>
      )}
      <PreviaKit kit={kit} rascunho={rascunho} />
    </View>
  );
}

// "Regras da casa": o gestor vê, escreve, pausa e apaga as preferências
// que o assistente segue em toda conversa. regras null = migração
// agente_regras ainda não rodada.
function RegrasDaCasa({
  visivel,
  regras,
  onFechar,
  onMudar,
}: {
  visivel: boolean;
  regras: RegraAgente[] | null | undefined;
  onFechar: () => void;
  onMudar: (regras: RegraAgente[]) => void;
}) {
  const [nova, setNova] = useState('');
  const [editando, setEditando] = useState<{ id: string; texto: string } | null>(null);
  const [ocupado, setOcupado] = useState(false);
  const ativas = (regras ?? []).filter((r) => r.ativa).length;

  const executar = async (acao: () => Promise<RegraAgente[]>) => {
    setOcupado(true);
    try {
      onMudar(await acao());
      return true;
    } catch (e) {
      alertar('Não deu certo', e instanceof Error ? e.message : 'Tente novamente.');
      return false;
    } finally {
      setOcupado(false);
    }
  };

  const adicionar = async () => {
    const texto = nova.trim();
    if (!regras || texto.length < 3) return;
    if (ativas >= MAX_REGRAS_ATIVAS) {
      alertar('Regras demais', `O limite é ${MAX_REGRAS_ATIVAS} regras ativas. Pause ou apague alguma.`);
      return;
    }
    const ok = await executar(async () => [...regras, await repository.criarRegraAgente(texto)]);
    if (ok) setNova('');
  };

  const salvarEdicao = async () => {
    if (!regras || !editando) return;
    const { id, texto } = editando;
    const ok = await executar(async () => {
      const alterada = await repository.atualizarRegraAgente(id, { texto });
      return regras.map((r) => (r.id === id ? alterada : r));
    });
    if (ok) setEditando(null);
  };

  const alternar = (regra: RegraAgente) => {
    if (!regras) return;
    if (!regra.ativa && ativas >= MAX_REGRAS_ATIVAS) {
      alertar('Regras demais', `O limite é ${MAX_REGRAS_ATIVAS} regras ativas. Pause ou apague alguma.`);
      return;
    }
    executar(async () => {
      const alterada = await repository.atualizarRegraAgente(regra.id, { ativa: !regra.ativa });
      return regras.map((r) => (r.id === regra.id ? alterada : r));
    });
  };

  const apagar = (regra: RegraAgente) => {
    if (!regras) return;
    confirmar('Apagar regra', `Apagar "${regra.texto}"?`, () => {
      executar(async () => {
        await repository.removerRegraAgente(regra.id);
        return regras.filter((r) => r.id !== regra.id);
      });
    }, { textoConfirmar: 'Apagar', destrutivo: true });
  };

  return (
    <Modal visible={visivel} transparent animationType="fade" onRequestClose={onFechar}>
      {/* O KeyboardAvoidingView da tela não alcança o Modal: sem este, o
          campo "Nova regra" fica debaixo do teclado no Android. */}
      <KeyboardAvoidingView style={styles.flex} behavior={Platform.OS === 'ios' ? 'padding' : 'height'}>
      <View style={styles.modalFundo}>
        <View style={styles.modalCaixa}>
          <View style={styles.modalTopo}>
            <Text style={styles.modalTitulo}>📌 Regras da casa</Text>
            <Pressable onPress={onFechar} hitSlop={8}>
              <Ionicons name="close" size={22} color={colors.textSecondary} />
            </Pressable>
          </View>
          <Text style={styles.modalDica}>
            Preferências que o assistente segue em toda conversa, para qualquer gestor. Ele também pode guardar uma regra quando
            você pedir na conversa ("guarda isso como regra"). Nenhuma regra libera passar do piso de margem.
          </Text>

          {regras === undefined ? (
            <ActivityIndicator color={colors.navy} />
          ) : regras === null ? (
            <Text style={styles.kitAviso}>
              As regras ainda não estão ativadas: falta rodar supabase/migracao_agente_regras.sql no Supabase.
            </Text>
          ) : (
            <>
              <ScrollView style={styles.modalLista} contentContainerStyle={{ gap: 8 }}>
                {regras.length === 0 && <Text style={styles.vazio}>Nenhuma regra ainda.</Text>}
                {regras.map((regra) =>
                  editando?.id === regra.id ? (
                    <View key={regra.id} style={styles.regraLinha}>
                      <TextInput
                        style={[styles.input, { flex: 1 }]}
                        value={editando.texto}
                        onChangeText={(texto) => setEditando({ id: regra.id, texto })}
                        maxLength={300}
                        multiline
                        autoFocus
                      />
                      <Pressable onPress={salvarEdicao} disabled={ocupado} hitSlop={6}>
                        <Ionicons name="checkmark" size={22} color={colors.navy} />
                      </Pressable>
                      <Pressable onPress={() => setEditando(null)} hitSlop={6}>
                        <Ionicons name="close" size={20} color={colors.textSecondary} />
                      </Pressable>
                    </View>
                  ) : (
                    <View key={regra.id} style={[styles.regraLinha, !regra.ativa && styles.regraPausada]}>
                      <Pressable style={{ flex: 1 }} onPress={() => setEditando({ id: regra.id, texto: regra.texto })}>
                        <Text style={styles.regraTexto}>
                          {regra.texto}
                          {regra.ativa ? '' : ' (pausada)'}
                        </Text>
                      </Pressable>
                      <Pressable onPress={() => alternar(regra)} disabled={ocupado} hitSlop={6}>
                        <Ionicons name={regra.ativa ? 'pause-circle-outline' : 'play-circle-outline'} size={22} color={colors.navy} />
                      </Pressable>
                      <Pressable onPress={() => apagar(regra)} disabled={ocupado} hitSlop={6}>
                        <Ionicons name="trash-outline" size={19} color={colors.red} />
                      </Pressable>
                    </View>
                  )
                )}
              </ScrollView>
              <View style={styles.regraLinha}>
                <TextInput
                  style={[styles.input, { flex: 1 }]}
                  value={nova}
                  onChangeText={setNova}
                  placeholder='Nova regra, ex.: "Genérico: desconto máximo de 15%"'
                  maxLength={300}
                  editable={!ocupado}
                  onSubmitEditing={adicionar}
                />
                <Pressable
                  style={[styles.botaoEnviar, (nova.trim().length < 3 || ocupado) && styles.desabilitado]}
                  onPress={adicionar}
                  disabled={nova.trim().length < 3 || ocupado}
                >
                  {ocupado ? <ActivityIndicator color={colors.white} size="small" /> : <Ionicons name="add" size={20} color={colors.white} />}
                </Pressable>
              </View>
              <Text style={styles.dica}>Toque no texto para editar. ⏸ pausa sem apagar.</Text>
            </>
          )}
        </View>
      </View>
      </KeyboardAvoidingView>
    </Modal>
  );
}

export function AgenteKitsScreen() {
  const { profile } = useAuth();
  const { width } = useWindowDimensions();
  const largo = width >= 900;

  const [historico, setHistorico] = useState<MensagemAgente[]>([]);
  const [rascunho, setRascunho] = useState<RascunhoCampanha>(rascunhoVazio());
  const [piso, setPiso] = useState(PISO_PADRAO);
  const [pisoTexto, setPisoTexto] = useState(String(PISO_PADRAO));
  const [carregado, setCarregado] = useState(false);
  const [texto, setTexto] = useState('');
  const [enviando, setEnviando] = useState(false);
  const [salvando, setSalvando] = useState(false);
  const [erro, setErro] = useState<string | null>(null);
  const [aba, setAba] = useState<'conversa' | 'rascunho'>('conversa');
  // undefined = ainda carregando; null = tabela não existe.
  const [regras, setRegras] = useState<RegraAgente[] | null | undefined>(undefined);
  const [verRegras, setVerRegras] = useState(false);
  const catalogoRef = useRef<Promise<ProdutoComVenda[]> | null>(null);
  const scrollRef = useRef<ScrollView>(null);

  const carregarRegras = useCallback(async (): Promise<RegraAgente[] | null> => {
    try {
      const lista = await repository.getRegrasAgente();
      setRegras(lista);
      return lista;
    } catch {
      // Falha de rede: segue sem regras nesta mensagem, tenta de novo na próxima.
      setRegras(undefined);
      return [];
    }
  }, []);

  useEffect(() => {
    if (profile?.role === 'gestor') carregarRegras();
  }, [profile?.role, carregarRegras]);

  useEffect(() => {
    AsyncStorage.getItem(CHAVE_SESSAO)
      .then((bruto) => {
        if (!bruto) return;
        const sessao = JSON.parse(bruto) as Sessao;
        setHistorico(sessao.historico ?? []);
        setRascunho(sessao.rascunho ?? rascunhoVazio());
        if (typeof sessao.piso === 'number') {
          setPiso(sessao.piso);
          setPisoTexto(String(sessao.piso));
        }
      })
      .catch(() => undefined)
      .finally(() => setCarregado(true));
  }, []);

  useEffect(() => {
    if (!carregado) return;
    const sessao: Sessao = { historico, rascunho, piso };
    AsyncStorage.setItem(CHAVE_SESSAO, JSON.stringify(sessao)).catch(() => undefined);
  }, [historico, rascunho, piso, carregado]);

  const obterCatalogo = useCallback(() => {
    if (!profile) return Promise.resolve([]);
    if (!catalogoRef.current) {
      catalogoRef.current = repository.getCatalogoComVenda(profile).catch((e) => {
        catalogoRef.current = null;
        throw e;
      });
    }
    return catalogoRef.current;
  }, [profile]);

  const rolarProFim = () => setTimeout(() => scrollRef.current?.scrollToEnd({ animated: true }), 50);

  const enviar = async () => {
    const mensagem = texto.trim();
    if (!profile || !mensagem || enviando) return;
    setTexto('');
    setErro(null);
    setEnviando(true);
    const comPergunta: MensagemAgente[] = [...historico, { role: 'user', content: mensagem }];
    setHistorico(comPergunta);
    rolarProFim();
    try {
      const regrasAtuais = regras === undefined ? await carregarRegras() : regras;
      await rodarAgente({
        historico: comPergunta,
        rascunho,
        ctx: { profile, piso, obterCatalogo, regras: regrasAtuais },
        aoAtualizar: (h, r) => {
          setHistorico(h);
          setRascunho(r);
          rolarProFim();
        },
        aoSalvar: (campanha) => alertar('Proposta salva', `"${campanha.nome}" está em Campanhas, aguardando aprovação.`),
        aoMudarRegras: setRegras,
      });
    } catch (e) {
      setErro(e instanceof Error ? e.message : 'Falha ao falar com o assistente.');
    } finally {
      setEnviando(false);
    }
  };

  const confirmarPiso = () => {
    const valor = parseDecimalBR(pisoTexto);
    if (Number.isFinite(valor) && valor >= 0 && valor <= 90) {
      setPiso(valor);
      setPisoTexto(String(valor));
    } else {
      setPisoTexto(String(piso));
      alertar('Piso inválido', 'Use um valor entre 0 e 90%.');
    }
  };

  const novaConversa = () => {
    const limpar = () => {
      setHistorico([]);
      setRascunho(rascunhoVazio());
      setErro(null);
      catalogoRef.current = null;
    };
    if (historico.length === 0 && rascunho.kits.length === 0) return limpar();
    confirmar('Nova conversa', 'Apagar a conversa e o rascunho atual? (O que já foi salvo como proposta continua em Campanhas.)', limpar, {
      textoConfirmar: 'Apagar',
      destrutivo: true,
    });
  };

  const totalPromocoes = rascunho.kits.filter((k) => k.tipo === 'unitario').length;
  const totalKits = rascunho.kits.length - totalPromocoes;
  const resumoItens = [
    totalPromocoes > 0 ? `${totalPromocoes} promoç${totalPromocoes === 1 ? 'ão' : 'ões'}` : null,
    totalKits > 0 ? `${totalKits} kit${totalKits === 1 ? '' : 's'}` : null,
  ]
    .filter(Boolean)
    .join(' e ');

  // Enquanto o assistente roda, a resposta dele sobrescreveria a remoção.
  const removerKit = (id: string) => {
    if (enviando) return;
    setRascunho((r) => ({ ...r, kits: r.kits.filter((k) => k.id !== id) }));
  };

  const salvarPeloBotao = () => {
    confirmar(
      'Salvar como proposta',
      `Salvar "${rascunho.nome || '(sem nome)'}" com ${resumoItens} como proposta? Ela vai para aprovação em Campanhas.`,
      async () => {
        setSalvando(true);
        try {
          const salva = await salvarProposta(rascunho, { piso });
          setRascunho(rascunhoVazio());
          setHistorico((h) => [...h, { role: 'assistant', content: `Salvei "${salva.nome}" como proposta. Ela está em Campanhas aguardando aprovação.` }]);
          alertar('Proposta salva', `"${salva.nome}" está em Campanhas, aguardando aprovação.`);
        } catch (e) {
          alertar('Não deu pra salvar', e instanceof Error ? e.message : 'Tente novamente.');
        } finally {
          setSalvando(false);
        }
      },
      { textoConfirmar: 'Salvar proposta' }
    );
  };

  // Resultado de cada ferramenta, pra marcar na conversa o que foi recusado.
  const resultados = useMemo(() => {
    const mapa = new Map<string, { ok?: boolean; erro?: string; erros?: string[]; recusados?: number }>();
    for (const m of historico) {
      if (m.role !== 'tool') continue;
      try {
        mapa.set(m.tool_call_id, JSON.parse(m.content));
      } catch {
        mapa.set(m.tool_call_id, {});
      }
    }
    return mapa;
  }, [historico]);

  if (profile?.role !== 'gestor') {
    return (
      <View style={styles.center}>
        <Text style={styles.vazio}>O assistente de promoções é só para gestor.</Text>
      </View>
    );
  }

  const conversa = (
    <View style={[styles.coluna, largo && styles.colunaConversa]}>
      <ScrollView ref={scrollRef} style={styles.mensagens} contentContainerStyle={styles.mensagensConteudo}>
        <View style={[styles.balao, styles.balaoAssistente]}>
          <Text style={styles.balaoTexto}>{BOAS_VINDAS}</Text>
        </View>
        {historico.map((m, i) => {
          if (m.role === 'user') {
            return (
              <View key={i} style={[styles.balao, styles.balaoGestor]}>
                <Text style={[styles.balaoTexto, styles.balaoTextoGestor]}>{m.content}</Text>
              </View>
            );
          }
          if (m.role !== 'assistant') return null;
          return (
            <View key={i}>
              {(m.tool_calls ?? []).map((chamada) => {
                const r = resultados.get(chamada.id);
                // montar_promocoes recusa item a item: mostra quantos.
                const recusa =
                  r && r.ok === false
                    ? r.erros?.[0] ?? r.erro ?? (r.recusados ? `${r.recusados} item(ns); o assistente explica abaixo` : null)
                    : null;
                return (
                  <Text key={chamada.id} style={[styles.atividade, recusa ? styles.atividadeRecusa : null]}>
                    {rotuloFerramenta(chamada.function.name, chamada.function.arguments)}
                    {recusa ? ` — recusado: ${recusa}` : ''}
                  </Text>
                );
              })}
              {m.content ? (
                <View style={[styles.balao, styles.balaoAssistente]}>
                  <Text style={styles.balaoTexto}>{m.content}</Text>
                </View>
              ) : null}
            </View>
          );
        })}
        {enviando && (
          <View style={styles.pensando}>
            <ActivityIndicator size="small" color={colors.navy} />
            <Text style={styles.pensandoTexto}>Pensando…</Text>
          </View>
        )}
        {erro && <Text style={styles.erro}>⚠️ {erro}</Text>}
      </ScrollView>

      <View style={styles.entrada}>
        <TextInput
          style={styles.campoMensagem}
          value={texto}
          onChangeText={setTexto}
          placeholder="Escreva para o assistente…"
          multiline
          editable={!enviando}
          onKeyPress={(e: any) => {
            // No navegador: Enter envia, Shift+Enter quebra linha.
            if (Platform.OS === 'web' && e.nativeEvent.key === 'Enter' && !e.nativeEvent.shiftKey) {
              e.preventDefault?.();
              enviar();
            }
          }}
        />
        <Pressable style={[styles.botaoEnviar, (!texto.trim() || enviando) && styles.desabilitado]} onPress={enviar} disabled={!texto.trim() || enviando}>
          <Ionicons name="send" size={18} color={colors.white} />
        </Pressable>
      </View>
    </View>
  );

  const painelRascunho = (
    <ScrollView
      style={[styles.coluna, largo && styles.colunaRascunho]}
      contentContainerStyle={styles.rascunhoConteudo}
      keyboardShouldPersistTaps="handled"
    >
      <Text style={styles.rascunhoTitulo}>Rascunho</Text>
      <Text style={styles.rotulo}>Nome da campanha</Text>
      <TextInput
        style={styles.input}
        value={rascunho.nome}
        placeholder="Peça ao assistente ou digite aqui"
        editable={!enviando}
        onChangeText={(nome) => setRascunho((r) => ({ ...r, nome }))}
      />
      <Text style={styles.validade}>
        Validade: {formatDateBR(rascunho.dataInicio)} a {formatDateBR(rascunho.dataFim)} (peça ao assistente para mudar)
      </Text>

      {rascunho.kits.length === 0 ? (
        <Text style={styles.vazio}>
          Nada ainda. As promoções e kits que o assistente montar aparecem aqui, com a prévia do cartaz.
        </Text>
      ) : (
        rascunho.kits.map((kit) => <CardKit key={kit.id} kit={kit} rascunho={rascunho} piso={piso} onRemover={removerKit} />)
      )}

      <Pressable
        style={[styles.botaoSalvar, (rascunho.kits.length === 0 || salvando || enviando) && styles.desabilitado]}
        onPress={salvarPeloBotao}
        disabled={rascunho.kits.length === 0 || salvando || enviando}
      >
        {salvando ? <ActivityIndicator color={colors.white} /> : <Text style={styles.botaoSalvarTexto}>Salvar como proposta</Text>}
      </Pressable>
      <Text style={styles.dica}>
        A proposta vai para Campanhas e precisa ser aprovada lá. Depois de aprovada, os cartazes saem em Cartazetes. As promoções de
        produto isolado vão no .txt do Trier; kit não vai: o preço do kit no caixa é cadastrado à mão.
      </Text>
    </ScrollView>
  );

  return (
    // Android é edge-to-edge: a janela não encolhe sozinha com o teclado.
    // Sem behavior no Android, a caixa de mensagem ficava coberta.
    <KeyboardAvoidingView style={styles.container} behavior={Platform.OS === 'ios' ? 'padding' : 'height'}>
      <View style={styles.cabecalho}>
        <View style={styles.cabecalhoTexto}>
          <Text style={styles.title}>🤖 Assistente de promoções</Text>
          <Text style={styles.subtitle}>
            Monte promoções e kits conversando. Preço e margem são calculados pelo app; nada passa do piso.
          </Text>
        </View>
        <View style={styles.pisoWrap}>
          <Text style={styles.rotulo}>Piso de margem (%)</Text>
          <TextInput
            style={styles.inputPiso}
            keyboardType="decimal-pad"
            value={pisoTexto}
            onChangeText={setPisoTexto}
            onBlur={confirmarPiso}
            editable={!enviando}
          />
        </View>
        <Pressable
          style={styles.botaoNova}
          onPress={() => {
            setVerRegras(true);
            carregarRegras();
          }}
          disabled={enviando}
          hitSlop={6}
        >
          <Ionicons name="pin-outline" size={16} color={colors.navy} />
          <Text style={styles.botaoNovaTexto}>
            Regras da casa{regras ? ` (${regras.filter((r) => r.ativa).length})` : ''}
          </Text>
        </Pressable>
        <Pressable style={styles.botaoNova} onPress={novaConversa} disabled={enviando} hitSlop={6}>
          <Ionicons name="refresh" size={16} color={colors.navy} />
          <Text style={styles.botaoNovaTexto}>Nova conversa</Text>
        </Pressable>
      </View>

      {!largo && (
        <View style={styles.abas}>
          {(['conversa', 'rascunho'] as const).map((opcao) => (
            <Pressable key={opcao} style={[styles.aba, aba === opcao && styles.abaAtiva]} onPress={() => setAba(opcao)}>
              <Text style={[styles.abaTexto, aba === opcao && styles.abaTextoAtiva]}>
                {opcao === 'conversa' ? 'Conversa' : `Rascunho (${rascunho.kits.length})`}
              </Text>
            </Pressable>
          ))}
        </View>
      )}

      <RegrasDaCasa
        visivel={verRegras}
        regras={regras}
        onFechar={() => setVerRegras(false)}
        onMudar={setRegras}
      />

      {largo ? (
        <View style={styles.linha}>
          {conversa}
          {painelRascunho}
        </View>
      ) : aba === 'conversa' ? (
        conversa
      ) : (
        painelRascunho
      )}
    </KeyboardAvoidingView>
  );
}

const styles = StyleSheet.create({
  flex: { flex: 1 },
  container: { flex: 1, backgroundColor: colors.background },
  center: { flex: 1, alignItems: 'center', justifyContent: 'center', padding: 24 },
  cabecalho: { flexDirection: 'row', alignItems: 'flex-end', flexWrap: 'wrap', gap: 12, padding: 16, paddingBottom: 8 },
  cabecalhoTexto: { flex: 1, minWidth: 220 },
  title: { fontSize: 20, fontWeight: '700', color: colors.textPrimary },
  subtitle: { fontSize: 12, color: colors.textSecondary, marginTop: 2, lineHeight: 17 },
  pisoWrap: { width: 130 },
  rotulo: { fontSize: 11, color: colors.textSecondary, fontWeight: '600', marginBottom: 4 },
  inputPiso: {
    backgroundColor: colors.white,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 10,
    paddingVertical: 6,
    fontSize: 14,
    color: colors.textPrimary,
  },
  botaoNova: { flexDirection: 'row', alignItems: 'center', gap: 4, paddingVertical: 8 },
  botaoNovaTexto: { color: colors.navy, fontWeight: '600', fontSize: 13 },
  abas: {
    flexDirection: 'row',
    backgroundColor: colors.white,
    borderRadius: 10,
    padding: 3,
    marginHorizontal: 16,
    marginBottom: 8,
    borderWidth: 1,
    borderColor: colors.border,
  },
  aba: { flex: 1, paddingVertical: 8, borderRadius: 8, alignItems: 'center' },
  abaAtiva: { backgroundColor: colors.navy },
  abaTexto: { fontSize: 12, fontWeight: '600', color: colors.textSecondary },
  abaTextoAtiva: { color: colors.white },
  linha: { flex: 1, flexDirection: 'row' },
  coluna: { flex: 1 },
  colunaConversa: { flex: 3, borderRightWidth: StyleSheet.hairlineWidth, borderRightColor: colors.border },
  colunaRascunho: { flex: 2 },
  mensagens: { flex: 1 },
  mensagensConteudo: { padding: 16, gap: 8 },
  balao: { maxWidth: '85%', borderRadius: 12, paddingHorizontal: 12, paddingVertical: 9 },
  balaoAssistente: { alignSelf: 'flex-start', backgroundColor: colors.white, borderWidth: 1, borderColor: colors.border },
  balaoGestor: { alignSelf: 'flex-end', backgroundColor: colors.navy },
  balaoTexto: { fontSize: 14, color: colors.textPrimary, lineHeight: 20 },
  balaoTextoGestor: { color: colors.white },
  atividade: { fontSize: 11, color: colors.textMuted, marginLeft: 4, marginVertical: 1 },
  atividadeRecusa: { color: colors.red },
  pensando: { flexDirection: 'row', alignItems: 'center', gap: 8, marginLeft: 4 },
  pensandoTexto: { fontSize: 12, color: colors.textSecondary },
  erro: { fontSize: 12, color: colors.red, marginLeft: 4 },
  entrada: {
    flexDirection: 'row',
    alignItems: 'flex-end',
    gap: 8,
    padding: 12,
    borderTopWidth: StyleSheet.hairlineWidth,
    borderTopColor: colors.border,
    backgroundColor: colors.white,
  },
  campoMensagem: {
    flex: 1,
    minHeight: 40,
    maxHeight: 120,
    backgroundColor: colors.background,
    borderRadius: 10,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 12,
    paddingVertical: 9,
    fontSize: 14,
    color: colors.textPrimary,
  },
  botaoEnviar: { backgroundColor: colors.navy, borderRadius: 10, width: 44, height: 40, alignItems: 'center', justifyContent: 'center' },
  desabilitado: { opacity: 0.5 },
  // Folga embaixo: o último campo do rascunho precisa ter para onde subir
  // quando o teclado abre.
  rascunhoConteudo: { padding: 16, paddingBottom: 140 },
  rascunhoTitulo: { fontSize: 15, fontWeight: '700', color: colors.textPrimary, marginBottom: 10 },
  input: {
    backgroundColor: colors.white,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 12,
    paddingVertical: 8,
    fontSize: 14,
    color: colors.textPrimary,
  },
  validade: { fontSize: 12, color: colors.textSecondary, marginTop: 6, marginBottom: 12 },
  vazio: { fontSize: 13, color: colors.textSecondary, lineHeight: 19 },
  cardKit: {
    backgroundColor: colors.white,
    borderRadius: 10,
    borderWidth: 1,
    borderColor: colors.border,
    padding: 12,
    marginBottom: 10,
  },
  linhaTopoKit: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  kitId: { fontSize: 11, fontWeight: '700', color: colors.white, backgroundColor: colors.navy, borderRadius: 6, paddingHorizontal: 6, paddingVertical: 2 },
  kitIdPromocao: { backgroundColor: colors.red },
  kitNome: { flex: 1, fontSize: 14, fontWeight: '700', color: colors.textPrimary },
  kitOferta: { fontSize: 13, color: colors.navy, fontWeight: '600', marginTop: 6 },
  kitLinha: { fontSize: 12, color: colors.textSecondary, marginTop: 3, lineHeight: 17 },
  kitMargem: { fontSize: 12, color: colors.textMuted, marginTop: 3 },
  kitMargemRuim: { color: colors.red, fontWeight: '600' },
  kitAviso: { fontSize: 12, color: colors.red, marginTop: 3 },
  botaoSalvar: { backgroundColor: colors.navy, borderRadius: 10, paddingVertical: 13, alignItems: 'center', marginTop: 8 },
  botaoSalvarTexto: { color: colors.white, fontWeight: '700', fontSize: 14 },
  dica: { fontSize: 11, color: colors.textMuted, marginTop: 10, lineHeight: 16 },
  modalFundo: { flex: 1, backgroundColor: 'rgba(0,0,0,0.4)', alignItems: 'center', justifyContent: 'center', padding: 16 },
  modalCaixa: { width: '100%', maxWidth: 560, maxHeight: '90%', backgroundColor: colors.background, borderRadius: 14, padding: 16 },
  modalTopo: { flexDirection: 'row', alignItems: 'center', justifyContent: 'space-between' },
  modalTitulo: { fontSize: 17, fontWeight: '700', color: colors.textPrimary },
  modalDica: { fontSize: 12, color: colors.textSecondary, lineHeight: 17, marginTop: 6, marginBottom: 12 },
  // flexShrink: com o teclado aberto a caixa encolhe; a lista cede espaço
  // para o campo "Nova regra" continuar à vista.
  modalLista: { maxHeight: 360, flexShrink: 1, marginBottom: 10 },
  regraLinha: { flexDirection: 'row', alignItems: 'center', gap: 10 },
  regraPausada: { opacity: 0.5 },
  regraTexto: {
    fontSize: 14,
    color: colors.textPrimary,
    lineHeight: 20,
    backgroundColor: colors.white,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 10,
    paddingVertical: 8,
  },
});
