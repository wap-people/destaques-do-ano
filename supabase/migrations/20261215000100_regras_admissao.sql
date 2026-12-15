-- =====================================================================
-- Regras de admissão (decisão de 15/12/2026)
--  * Votar e ser votado NÃO tem mais data de corte: vale todo colaborador ativo
--    da importação. Continuam fora: aprendiz, estagiário, temporário, terceiro,
--    aposentado por invalidez e desligado.
--  * config.data_corte passa a valer SÓ para duas categorias, e muda para 01/12/2026:
--      - Vim para ficar:       admitidos entre vim_para_ficar_desde (01/12/2025) e data_corte (01/12/2026)
--      - Colaborador de Ouro:  admitidos até data_corte (01/12/2026)
--  * Liderança, Patrocinador e High Potential: sem regra de admissão.
-- =====================================================================

alter table public.categorias drop constraint categorias_regra_check;
alter table public.categorias add constraint categorias_regra_check
  check (regra in ('todos', 'admitidos_12m', 'admitidos_ate_corte', 'hipo'));

update public.categorias set regra = 'admitidos_ate_corte' where codigo = 'OURO';

update public.config set data_corte = '2026-12-01' where true;
comment on column public.config.data_corte is
  'Limite de admissão das categorias Vim para ficar e Colaborador de Ouro. Não restringe quem vota.';

-- Quem ficou inelegível só pela antiga data de corte volta a ser elegível.
update public.pessoas set elegivel = true, motivo_inelegivel = null
where motivo_inelegivel like 'Admitido após%';

-- Fonte única da regra "quem pode receber voto de quem" (sempre dentro da mesma empresa).
create or replace function interno.candidatos(p_eleitor uuid)
returns table (categoria text, candidato_id uuid)
language sql stable
set search_path = '' as $$
  select k.codigo, p.id
  from public.categorias k
  cross join (select id, unidade, empresa from public.pessoas where id = p_eleitor) e
  join public.config cfg on cfg.empresa = e.empresa
  join public.pessoas p
    on p.empresa = e.empresa
   and p.ativo and p.elegivel
   and (cfg.permitir_auto_voto or p.id <> e.id)
   and (k.escopo = 'geral' or p.unidade = e.unidade)
   and (    k.regra = 'todos'
        or (k.regra = 'admitidos_12m' and p.data_admissao between cfg.vim_para_ficar_desde and cfg.data_corte)
        or (k.regra = 'admitidos_ate_corte' and p.data_admissao <= cfg.data_corte)
        or (k.regra = 'hipo' and p.high_potential))
$$;

-- Importação: sai a data de corte da elegibilidade (o resto da função não muda).
create or replace function public.importar_ativos(p_empresa text, p_linhas jsonb, p_simular boolean default true)
returns jsonb language plpgsql volatile security definer
set search_path = public, extensions as $$
declare
  emp text;
  cfg config;
  pep text;
  res jsonb;
  n_ativos_antes int;
begin
  perform interno.exigir_admin();
  emp := interno.empresa_valida(p_empresa);
  if p_linhas is null or jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then
    raise exception 'planilha vazia';
  end if;
  if jsonb_array_length(p_linhas) > 20000 then raise exception 'planilha grande demais'; end if;
  select * into cfg from config where empresa = emp;
  pep := interno.pepper();
  select count(*) into n_ativos_antes from pessoas where empresa = emp and ativo;

  drop table if exists pg_temp._imp;
  create temp table _imp on commit drop as
  select
    t.ord::int                                               as linha,
    interno.cpf_digitos(t.l->>'cpf')                         as cpf,
    nullif(btrim(regexp_replace(coalesce(t.l->>'nome', ''), '\s+', ' ', 'g')), '') as nome,
    interno.data_iso(t.l->>'nascimento')                     as nasc,
    interno.data_iso(t.l->>'admissao')                       as adm,
    nullif(btrim(t.l->>'matricula'), '')                     as matricula,
    nullif(btrim(t.l->>'cargo'), '')                         as cargo,
    nullif(btrim(t.l->>'setor'), '')                         as setor,
    nullif(btrim(t.l->>'unidade'), '')                       as unidade_original,
    nullif(btrim(t.l->>'vinculo'), '')                       as vinculo_planilha,
    nullif(btrim(t.l->>'situacao'), '')                      as situacao,
    null::text as motivo_ignorado, null::text as cpf_hash, null::text as nasc_hash, null::text as unidade,
    null::text as motivo_inelegivel, null::text as vinculo, false as desligado, null::text as acao
  from jsonb_array_elements(p_linhas) with ordinality t(l, ord);

  update _imp set motivo_ignorado = case
      when not interno.cpf_valido(cpf) then 'CPF inválido'
      when nome is null then 'Sem nome'
      when nasc is null then 'Data de nascimento inválida'
      when adm is null then 'Data de admissão inválida'
    end
  where true;   -- o Supabase (pg_safeupdate) recusa UPDATE sem WHERE

  update _imp i set motivo_ignorado = 'CPF repetido na planilha'
  from (select linha, row_number() over (partition by cpf order by linha) rn from _imp where motivo_ignorado is null) d
  where d.linha = i.linha and d.rn > 1;

  update _imp set
    cpf_hash  = encode(hmac(convert_to(cpf, 'UTF8'), convert_to(pep, 'UTF8'), 'sha256'), 'hex'),
    nasc_hash = encode(hmac(convert_to(cpf || '|' || to_char(nasc, 'YYYY-MM-DD'), 'UTF8'), convert_to(pep, 'UTF8'), 'sha256'), 'hex'),
    unidade   = interno.normalizar_unidade(unidade_original, emp),
    desligado = interno.situacao_desligado(situacao),
    motivo_inelegivel = coalesce(
      interno.motivo_vinculo(vinculo_planilha, cargo),
      case when interno.chave(setor) ~ 'apinvalidez|aposentad'
             or interno.chave(cargo) ~ 'aposentad' then 'Aposentadoria por invalidez' end),
    vinculo = coalesce(vinculo_planilha,
      case when interno.motivo_vinculo(null, cargo) like 'Aprendiz%' then 'Aprendiz'
           when interno.motivo_vinculo(null, cargo) like 'Estagi%' then 'Estagiário'
           else 'Efetivo (CLT)' end)
  where motivo_ignorado is null;

  update _imp set cpf = null where true;   -- CPF em texto não é mais necessário

  update _imp i set acao = case
      when i.desligado then 'desligado_planilha'
      when p.id is null then 'novo'
      when not p.ativo then 'reativado'
      else 'atualizado' end
  from _imp i2
  left join pessoas p on p.empresa = emp and p.cpf_hash = i2.cpf_hash
  where i2.linha = i.linha and i.motivo_ignorado is null;

  with desl as (
    select p.id, p.nome, p.unidade from pessoas p
    where p.empresa = emp and p.ativo and not exists (
      select 1 from _imp i where i.cpf_hash = p.cpf_hash and i.motivo_ignorado is null and not i.desligado)
  )
  select jsonb_build_object(
    'empresa', emp,
    'simulado', p_simular,
    'total_linhas', (select count(*) from _imp),
    'novos', (select count(*) from _imp where acao = 'novo'),
    'atualizados', (select count(*) from _imp where acao = 'atualizado'),
    'reativados', (select count(*) from _imp where acao = 'reativado'),
    'desligados', (select count(*) from desl),
    'ignorados', (select count(*) from _imp where motivo_ignorado is not null),
    'inelegiveis', (select count(*) from _imp where acao in ('novo','atualizado','reativado') and motivo_inelegivel is not null),
    'elegiveis', (select count(*) from _imp where acao in ('novo','atualizado','reativado') and motivo_inelegivel is null),
    'ativos_antes', n_ativos_antes,
    'alerta_desligamentos', n_ativos_antes > 0 and (select count(*) from desl) > greatest(10, n_ativos_antes * 0.2),
    'por_unidade', (select coalesce(jsonb_agg(x order by x->>'unidade'), '[]'::jsonb) from (
        select jsonb_build_object('unidade', unidade, 'total', count(*),
          'elegiveis', count(*) filter (where motivo_inelegivel is null),
          'admitidos_12m', count(*) filter (where motivo_inelegivel is null and adm between cfg.vim_para_ficar_desde and cfg.data_corte)) x
        from _imp where acao in ('novo','atualizado','reativado') group by unidade) s),
    'unidades', (select coalesce(jsonb_agg(x order by x->>'final', x->>'original'), '[]'::jsonb) from (
        select jsonb_build_object('original', coalesce(unidade_original, '(vazio)'), 'final', unidade, 'qtd', count(*)) x
        from _imp where motivo_ignorado is null group by unidade_original, unidade) s),
    'motivos_inelegiveis', (select coalesce(jsonb_object_agg(motivo_inelegivel, n), '{}'::jsonb) from (
        select motivo_inelegivel, count(*) n from _imp
        where acao in ('novo','atualizado','reativado') and motivo_inelegivel is not null group by 1) s),
    'lista_inelegiveis', (select coalesce(jsonb_agg(jsonb_build_object('linha', linha, 'nome', nome, 'unidade', unidade, 'motivo', motivo_inelegivel) order by linha), '[]'::jsonb)
        from _imp where acao in ('novo','atualizado','reativado') and motivo_inelegivel is not null),
    'lista_ignorados', (select coalesce(jsonb_agg(jsonb_build_object('linha', linha, 'nome', nome, 'motivo', motivo_ignorado) order by linha), '[]'::jsonb)
        from _imp where motivo_ignorado is not null),
    'lista_desligados', (select coalesce(jsonb_agg(jsonb_build_object('nome', nome, 'unidade', unidade) order by nome), '[]'::jsonb) from desl),
    'lista_reativados', (select coalesce(jsonb_agg(jsonb_build_object('nome', nome, 'unidade', unidade) order by nome), '[]'::jsonb)
        from _imp where acao = 'reativado')
  ) into res;

  if p_simular then return res; end if;

  insert into pessoas (empresa, cpf_hash, nasc_hash, nome, matricula, cargo, setor, unidade_original, unidade,
                       data_admissao, vinculo, elegivel, motivo_inelegivel)
  select emp, cpf_hash, nasc_hash, nome, matricula, cargo, setor, unidade_original, unidade,
         adm, vinculo, motivo_inelegivel is null, motivo_inelegivel
  from _imp where acao = 'novo';

  update pessoas p set
    nasc_hash = i.nasc_hash, nome = i.nome, matricula = i.matricula, cargo = i.cargo, setor = i.setor,
    unidade_original = i.unidade_original, unidade = i.unidade, data_admissao = i.adm,
    vinculo = i.vinculo, elegivel = i.motivo_inelegivel is null, motivo_inelegivel = i.motivo_inelegivel,
    ativo = true, desligado_em = null
  from _imp i
  where p.empresa = emp and i.acao in ('atualizado', 'reativado') and p.cpf_hash = i.cpf_hash;

  -- Desligamento lógico SÓ dentro da empresa importada. Nada é apagado.
  update pessoas p set ativo = false, desligado_em = now()
  where p.empresa = emp and p.ativo and not exists (
    select 1 from _imp i where i.cpf_hash = p.cpf_hash and i.motivo_ignorado is null and not i.desligado);

  insert into importacoes (empresa, feito_por, tipo, novos, atualizados, desligados, ignorados, detalhes)
  values (emp, auth.uid(), 'ativos',
    (res->>'novos')::int, (res->>'atualizados')::int + (res->>'reativados')::int,
    (res->>'desligados')::int, (res->>'ignorados')::int,
    jsonb_build_object('total_linhas', res->'total_linhas', 'reativados', res->'reativados',
      'elegiveis', res->'elegiveis', 'inelegiveis', res->'inelegiveis',
      'motivos_inelegiveis', res->'motivos_inelegiveis', 'por_unidade', res->'por_unidade'));
  return res;
end $$;
