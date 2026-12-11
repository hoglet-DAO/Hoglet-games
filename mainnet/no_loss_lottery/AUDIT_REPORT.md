# Reporte de Auditoría de Seguridad — `no_loss_lottery`

- **Paquete Auditado:** `no_loss_lotto` (`smart_contract/final/testnet/no_loss_lottery`)
- **Red / Entorno:** Supra Move VM (Testnet candidate → Pre-Mainnet review)
- **Módulos en Alcance:**
  - `no_loss_lottery::no_loss_lottery` (`sources/no_loss_lottery.move` — 1,857 líneas)
  - `no_loss_lottery::flash_loan` (`sources/flash_loan.move` — 254 líneas)
  - `Move.toml` (30 líneas)
  - Especificaciones adjuntas: `LOTTERY_LIFECYCLE_ARCHITECTURE.md`, `NO_LOSS_LOTTERY_UIX_SPEC.md`
- **Dependencias Externas Verificadas contra Código Fuente:**
  - `dfmm_framework::poel` y `dfmm_framework::iAsset` (`POEL_contracts/testnet`)
  - `game_addr::dvrf_manager` (`smart_contract/final/testnet/dvrf_manager`)
  - `zap_addr::zap_router_lottery` (`smart_contract/final/testnet/zap_router_lottery`)
  - `supra_addr::supra_vrf` y `supra_addr::deposit` (`supra-ecosystem`)
  - `supra_framework` (`primary_fungible_store`, `fungible_asset`, `coin`, `object`)

---

## 1. Resumen Ejecutivo

La arquitectura de **`no_loss_lottery`** muestra un nivel de ingeniería sólido en sus invariantes centrales:
1. **Aislamiento estricto del principal:** El capital depositado vive en `PrimaryFungibleStore` de cada `iAsset` en la cuenta recurso de la bóveda (`NO_LOSS_LOTTERY_V2`), mientras que los premios se pagan exclusivamente en `SupraCoin` limitado por `min(state.prize_pool, coin::balance<SupraCoin>(vault_address))`. Ningún sorteo ni desajuste de `prize_pool` puede drenar los `iAssets` de los usuarios.
2. **Selección ponderada $O(\log N)$ y Rollover $O(1)$:** La combinación de árbol de Fenwick de cota fija (`FENWICK_SIZE = 2^20`), reciclaje de IDs (`free_ids`) y liquidación perezosa por época mantiene consistente la suma de tickets activos.
3. **Resiliencia ante fallos de dVRF:** El bloqueo temporal de retiros/flash-loans durante `awaiting_randomness` evita arbitraje post-snapshot, el binding de `pending_vrf_nonce` neutraliza callbacks obsoletos o duplicados, y `cancel_stalled_draw()` impide que un callback perdido congele los fondos permanentemente.

Sin embargo, la auditoría identificó **2 vulnerabilidades de severidad ALTA (DoS permanente / agotamiento Sybil a muy bajo costo)**, **3 hallazgos de severidad MEDIA**, **5 de severidad BAJA** y **2 INFORMATIVOS** que deben corregirse antes de pasar a producción (Mainnet).

### Resumen de Hallazgos

| ID | Severidad | Título | Ubicación |
| :--- | :---: | :--- | :--- |
| **HIGH-01** | 🔴 Alta | DoS permanente (`OUT_OF_GAS`) en `draw()` y `activate_pending_tickets()` mediante acumulación no acotada de entradas obsoletas (`!live`) en `pending_queue` | `no_loss_lottery.move` L638–L687 |
| **HIGH-02** | 🔴 Alta | Agotamiento permanente de `FENWICK_SIZE` (`1,048,576` IDs) e inundación de cola por ~\$1.05 USD vía `deposit_fa_for` sin depósito mínimo significativo | `no_loss_lottery.move` L61, L76, L791–L814, L867–L884 |
| **MED-01** | 🟠 Media | Desalineación de permisos entre `@no_loss_lottery` (signer del cliente dVRF en `supra_addr::deposit`) y `state.admin` (`@HOGL`) | `no_loss_lottery.move` L274–L290, L323–L347 |
| **MED-02** | 🟠 Media | Valuación estática de tickets al precio histórico de depósito genera un efecto trinquete (*one-way ticket ratchet*) entre activos volátiles y estables | `no_loss_lottery.move` L435–L507, L880–L883 |
| **MED-03** | 🟠 Media | Fondos `SupraCoin` enviados directamente al vault quedan bloqueados para siempre (falta `sponsor_prize_pool` y manejo de excedentes) | `no_loss_lottery.move` L743–L757, L1057–L1058, L1326–L1332 |
| **LOW-01** | 🟡 Baja | `to_tickets` asume `ASSET_DECIMALS = 8` fijo y paridad 1:1 entre `iAsset` y activo subyacente sin consultar `iAsset::preview_redeem` ni `fungible_asset::decimals` | `no_loss_lottery.move` L60, L435–L438 |
| **LOW-02** | 🟡 Baja | Redondeo hacia abajo (`floor`) en `position_reduce` favorece al usuario que retira parcialmente hasta `< 1` ticket (1 micro-USD) por retiro | `no_loss_lottery.move` L494–L507 |
| **LOW-03** | 🟡 Baja | `can_draw()` devuelve `true` aunque `draw()` vaya a abortar con `E_PENDING_ACTIVATION_REMAINING`, y no existe `#[view]` para inspeccionar la cola pendiente | `no_loss_lottery.move` L1053–L1054, L1234–L1242 |
| **LOW-04** | 🟡 Baja | `get_rewards_maturity_seconds()` puede abortar en épocas tempranas de red por `EINVALID_EPOCH` en `iAsset::get_withdraw_timer_for_user` | `no_loss_lottery.move` L1225–L1232 |
| **LOW-05** | 🟡 Baja | `flash_loan::set_flash_loan_config` no acota `min_fee`, usa un `min_fee` nominal único para activos de distinto valor y no bloquea llamadas cruzadas a `no_loss_lottery` | `flash_loan.move` L31, L186–L219 |
| **INFO-01** | 🔵 Info | Divergencia severa entre el código actual y la documentación (`LOTTERY_LIFECYCLE_ARCHITECTURE.md` y `NO_LOSS_LOTTERY_UIX_SPEC.md`) | Docs `.md` del paquete |
| **INFO-02** | 🔵 Info | Dependencias Git apuntan a ramas mutables (`main`/`dev`), `flash_loan.move` carece de tests unitarios y `register_deposit` recibe `tickets` externo por testing | `Move.toml` L12–L30, `flash_loan.move`, `no_loss_lottery.move` L783 |

---

## 2. Verificación Matemática de Invariantes Clave

Antes de detallar los hallazgos, se verificaron formalmente contra el código fuente del paquete y del framework de Supra las siguientes propiedades de seguridad:

1. **Conservación exacta entre posiciones, buckets de usuario, totales globales y árbol de Fenwick:**
   Para todo usuario $u$, definiendo $F(u)$ como su peso en `fenwick_tree`, $A(u) = \text{ut.active\_tickets}$, $P_{\text{mat}}(u) = \text{ut.pending\_tickets}$ si $\text{current\_epoch} > \text{ut.pending\_epoch}$ (0 en caso contrario), y $P_{\text{cur}}(u) = \text{ut.pending\_tickets}$ si $\text{current\_epoch} == \text{ut.pending\_epoch}$:
   - $\forall u,\; F(u) = A(u)$ en todo momento.
   - $\forall u,\; \sum_{a \in \text{pos}(u)} \text{tickets}_a = A(u) + P_{\text{mat}}(u) + P_{\text{cur}}(u)$. En `split_removal(rm, A, P)`, como `rm <= A + P`, se cumple $r_a = \lfloor \frac{\text{rm} \cdot A}{A + P} \rfloor \le A$ y $r_p = \text{rm} - r_a = \lceil \frac{\text{rm} \cdot P}{A + P} \rceil \le P$, por lo que $r_a + r_p = \text{rm}$ sin pérdida ni deriva por truncamiento entre `user_positions` y `user_tickets`.
   - $\sum_u (A(u) + P_{\text{mat}}(u)) = \text{state.total\_tickets\_active}$ y $\sum_u P_{\text{cur}}(u) = \text{state.total\_tickets\_pending}$.
   - Cuando `activate_pending_batch_internal` retorna `0`, $\forall u,\; P_{\text{mat}}(u) = 0$, garantizando $\sum_{i=1}^{\text{next\_participant\_id}} \text{Fenwick}[i] = \text{state.total\_tickets\_active}$.

2. **Ausencia de selección de IDs liberados (`free_ids`) en `fenwick_find_prefix`:**
   En `fenwick_find_prefix` (L582–L603), la condición `if (rem >= val)` (con `>=`) garantiza que cualquier prefijo o slot con `0` tickets (usuarios que retiraron el 100% y liberaron su ID) sea saltado siempre (`rem >= 0` es verdadero para todo `u128`). Para cualquier `0 <= target < total_tickets_active`, el `winner_id = idx + 1` retornado tiene estrictamente `active_tickets > 0` y existe en `id_to_user`.

3. **Resistencia a tokens falsos en `deposit_fa_for`:**
   Aunque cualquier `Object<Metadata>` puede pasarse a `deposit_iasset` / `deposit_fa_for`, `asset_price_usd` invoca `dfmm_framework::iAsset::get_asset_price`, la cual ejecuta `borrow_global<LiquidityTableItems>(asset_addr)`. Como `LiquidityTableItems` solo puede instanciarse dentro de `iAsset::create_new_iasset`, cualquier `FungibleAsset` ajeno a PoEL aborta toda la transacción.

4. **Resistencia de `pay_prize` ante `object::burn` del `PrimaryFungibleStore` del ganador:**
   Se verificó en `supra_framework::primary_fungible_store` (`L165–L169`, `test_transfer_to_burnt_store`) que depositar `SupraCoin` convertido a FA hacia una cuenta inexistente o con `PrimaryFungibleStore` quemado (`TombStone`) **no aborta**, evitando que un ganador malicioso bloquee `fulfill_randomness`.

5. **Integridad de principal durante Flash Loans ante reentrada por composición:**
   `flash_loan::repay` exige simultáneamente `fungible_asset::amount(&fa) >= borrowed_amount + fee_amount` sobre el `FungibleAsset` entregado **y** `vault_balance_after >= vault_balance_before`. Por ello, depositar los fondos prestados en `deposit_fa_for` durante el préstamo no permite repagar el recibo *Hot Potato*, y el hook dispatchable `iAsset::withdraw` actualiza el índice de recompensas de PoEL antes de extraer la liquidez.

---

## 3. Hallazgos Detallados

---

### [HIGH-01] DoS Permanente (`OUT_OF_GAS`) en `draw()` y `activate_pending_tickets()` por Bucle No Acotado de Entradas Obsoletas (`!live`)

- **Severidad:** 🔴 Alta
- **Ubicación:** `sources/no_loss_lottery.move` L638–L687 (`activate_pending_batch_internal`), L955–L958 (`activate_pending_tickets`), L1053–L1054 (`draw`).

#### Descripción
En `activate_pending_batch_internal(state, max_count)`, el contador `processed` que limita el consumo de gas a `max_count` **solo se incrementa cuando una entrada está viva (`live == true`) y madura**, pero **no se incrementa cuando se eliminan entradas obsoletas (`!live`)**:

```move
// sources/no_loss_lottery.move:642-661
while (state.queue_head < state.queue_tail) {
    let idx = state.queue_head + 1;
    let entry = *smart_table::borrow(&state.pending_queue, idx);

    let live = false;
    if (smart_table::contains(&state.user_tickets, entry.user)) {
        let ut = smart_table::borrow(&state.user_tickets, entry.user);
        live = ut.in_pending_queue && ut.pending_epoch == entry.epoch;
    };

    if (!live) {
        smart_table::remove(&mut state.pending_queue, idx);
        state.queue_head = state.queue_head + 1;
        continue // <--- NO incrementa `processed` ni verifica `max_count`
    };

    if (current_epoch <= entry.epoch) return 0;
    if (processed >= max_count) return 1;
    ...
```

El comentario en L636 asume `Cost is O(batch + stale)` bajo la premisa de que `stale` es pequeño. Sin embargo, tanto `deposit_iasset` como `withdraw_iasset` son funciones `public entry fun` (invocables en bucle desde cualquier módulo o script Move externo con `&signer`) sin comisión de protocolo y con un piso de **1 micro-USD (`1` ticket)**.

#### Escenario de Explotación
1. Con apenas 1 micro-USD de cualquier `iAsset` (p. ej. `100` unidades base de `iUSDT`), un atacante ejecuta un bucle de `deposit_iasset` seguido inmediatamente de `withdraw_iasset`:
   - `deposit_iasset` inserta `PendingEntry { user, epoch }` en `state.pending_queue` (`queue_tail += 1`, `in_pending_queue = true`).
   - `withdraw_iasset` retira el 100% del monto, pone `in_pending_queue = false` y elimina `user_tickets`, dejando la entrada en `pending_queue` en estado `!live` (obsoleta).
2. Repetir este ciclo 30,000–50,000 veces a lo largo de varias transacciones acumula decenas de miles de entradas `!live` consecutivas al frente de `state.pending_queue` con **cero capital neto bloqueado**.
3. Cuando llega la hora del sorteo:
   - `draw()` llama a `activate_pending_batch_internal(state, 200)` e intenta ejecutar 50,000 lecturas + `smart_table::remove` en **una sola transacción**, abortando por **`OUT_OF_GAS`**.
   - Si el keeper intenta limpiar la cola llamando a `activate_pending_tickets(1)` (¡o incluso `activate_pending_tickets(0)`!), el bucle `if (!live) { ... continue }` se ejecuta **antes** de `if (processed >= max_count)` y sin incrementar `processed`, por lo que también intenta borrar las 50,000 entradas en una sola transacción y **aborta igualmente por `OUT_OF_GAS`**.
   - **Resultado:** La lotería queda permanentemente bloqueada para futuros sorteos sin vía de recuperación on-chain.

#### Recomendación
Contabilizar un límite de pasos totales de iteración (`steps`, incluyendo tanto limpieza de entradas `!live` como activaciones `live`), verificando primero si la cabeza de la cola ya es una entrada viva aún no madura (`return 0`):

```move
fun activate_pending_batch_internal(state: &mut GlobalState, max_count: u64): u64 {
    let current_epoch = state.current_epoch;
    let steps: u64 = 0;

    while (state.queue_head < state.queue_tail) {
        let idx = state.queue_head + 1;
        let entry = *smart_table::borrow(&state.pending_queue, idx);

        let live = false;
        if (smart_table::contains(&state.user_tickets, entry.user)) {
            let ut = smart_table::borrow(&state.user_tickets, entry.user);
            live = ut.in_pending_queue && ut.pending_epoch == entry.epoch;
        };

        // Si la cabeza está viva y aún no maduró, nada detrás ha madurado: cola lista para draw().
        if (live && current_epoch <= entry.epoch) return 0;

        // Acotar tanto eliminaciones `!live` como activaciones `live` para evitar OUT_OF_GAS.
        if (steps >= max_count) return 1;
        steps = steps + 1;

        if (!live) {
            smart_table::remove(&mut state.pending_queue, idx);
            state.queue_head = state.queue_head + 1;
            continue
        };

        let to_add = {
            let ut = smart_table::borrow_mut(&mut state.user_tickets, entry.user);
            let add = ut.pending_tickets;
            ut.active_tickets = ut.active_tickets + add;
            ut.pending_tickets = 0;
            ut.pending_epoch = current_epoch;
            ut.in_pending_queue = false;
            add
        };
        if (to_add > 0) {
            let id = ensure_participant_id(state, entry.user);
            fenwick_add(&mut state.fenwick_tree, FENWICK_SIZE, id, to_add);
        };

        smart_table::remove(&mut state.pending_queue, idx);
        state.queue_head = state.queue_head + 1;
    };

    if (state.queue_head == state.queue_tail) {
        state.queue_head = 0;
        state.queue_tail = 0;
    };
    0
}
```

---

### [HIGH-02] Agotamiento Permanente de `FENWICK_SIZE` (`1,048,576`) e Inundación de Cola por ~\$1.05 USD vía `deposit_fa_for`

- **Severidad:** 🔴 Alta
- **Ubicación:** `sources/no_loss_lottery.move` L61 (`TICKET_DECIMALS`), L76 (`FENWICK_SIZE`), L791–L814 (`register_deposit`), L867–L884 (`deposit_fa_for`).

#### Descripción
El contrato retrasa la asignación de IDs del árbol de Fenwick hasta la activación (L807–L808) para que el *churn* de depositar y retirar polvo no agote `FENWICK_SIZE = 1_048_576`. Sin embargo, convergen tres decisiones de diseño:
1. `register_deposit` acepta cualquier depósito con `tickets > 0`, donde **`1` ticket equivale a 1 micro-USD (\$0.000001)** (L791–L792).
2. `public fun deposit_fa_for(beneficiary: address, iasset_fa: FungibleAsset)` permite acreditar depósitos a **cualquier dirección arbitraria `beneficiary`** sin requerir su `&signer` ni que la cuenta exista on-chain.
3. No existe mecanismo para purgar cuentas de polvo ni ampliar `FENWICK_SIZE`.

#### Escenario de Explotación
1. Un atacante despliega un contrato auxiliar que divide un `FungibleAsset` en fragmentos de `1` micro-USD (`1` ticket) y llama en bucle a `no_loss_lottery::deposit_fa_for(@0xdead00001, fa_1_ticket)` para direcciones inexistentes (sin clave privada conocida).
2. **Impacto 1 — Inundación semanal del keeper por centavos:** Con solo **\$0.01 USD** (10,000 direcciones en ~25–40 transacciones batch), tras el rollover de época el atacante obliga al keeper a ejecutar **50 transacciones secuenciales** de `activate_pending_tickets(200)` antes de que `draw()` deje de abortar con `E_PENDING_ACTIVATION_REMAINING`.
3. **Impacto 2 — Bloqueo permanente de nuevos usuarios (`E_FENWICK_FULL`):** El capital total requerido para depositar 1 ticket en **`1,048,576` direcciones muertas** es:
   $$1{,}048{,}576 \times \$0.000001 = \mathbf{\$1.048576\text{ USD}}$$
   Una vez activadas esas entradas, las `1,048,576` direcciones muertas ocupan permanentemente todos los slots `[1..FENWICK_SIZE]` (nadie posee sus claves privadas para llamar a `withdraw_iasset` y ejecutar `release_participant_id`). A partir de ese instante, `state.next_participant_id == FENWICK_SIZE` y `free_ids` queda vacío: **ningún usuario nuevo podrá depositar jamás en el protocolo** (L810–L813 aborta con `E_FENWICK_FULL`).

#### Recomendación
1. Imponer un **mínimo económico real de tickets** para abrir posición / depositar (por ejemplo, `min_deposit_tickets: u128` configurable por `admin`, con valor por defecto `1_000_000` = **\$1.00 USD** y piso mínimo `100_000` = \$0.10 USD):
   - Con un mínimo de \$1.00 USD por participante, agotar `FENWICK_SIZE` pasa de costar **\$1.05 USD** a requerir **\$1,048,576 USD bloqueados permanentemente** (cuyo rendimiento PoEL iría íntegro al pozo de premios).
2. Opcionalmente, restringir `deposit_fa_for` si se desea permitir únicamente routers autorizados o exigir que si `beneficiary` es un participante nuevo (`!smart_table::contains(&state.user_tickets, beneficiary)`), el depósito inicial supere un umbral mayor (p. ej. \$1.00–\$5.00 USD).

---

### [MED-01] Desalineación de Control Operativo dVRF entre `@no_loss_lottery` (Package Signer) y `state.admin` (`@HOGL`)

- **Severidad:** 🟠 Media
- **Ubicación:** `sources/no_loss_lottery.move` L274–L290 (`init_module`), L323–L347 (`transfer_admin` / `accept_admin`); `supra_addr::deposit` L55–L71.

#### Descripción
En `init_module(admin: &signer)`:
- `admin` es el `&signer` de la cuenta donde se publica el paquete (`@no_loss_lottery`).
- `dvrf_manager::register_game<LotteryClient>(admin)` registra a **`@no_loss_lottery`** como `client_address` en Supra dVRF V2 (`deposit::whitelist_client_address` + `deposit::init_vrf_module<LotteryClient>`).
- Sin embargo, el administrador lógico del protocolo se guarda en `GlobalState.admin = @HOGL` (transferible vía `transfer_admin`/`accept_admin`), y `GlobalState` solo conserva `treasury_cap` de la sub-cuenta vault (`SEED = b"NO_LOSS_LOTTERY_V2"`), **no** un `SignerCapability` de `@no_loss_lottery`.

En el módulo nativo `supra_addr::deposit`, las funciones críticas de mantenimiento del cliente dVRF exigen `client: &signer` (`@no_loss_lottery`):
- `deposit::update_max_txn_fee(user: &signer, max_txn_fee: u64)`
- `deposit::update_max_callback_txn_fee<LotteryClient>(client: &signer, max_callback_txn_fee: u64)`
- `deposit::enable_module<LotteryClient>(client: &signer)` / `disable_module<LotteryClient>(client: &signer)`
- `deposit::withdraw_fund(sender: &signer, withdraw_amount: u64)`

#### Impacto
- **Si `@no_loss_lottery` se despliega en una Resource Account sin `SignerCapability` guardada (o se quema la llave del deployer):** Nadie podrá invocar jamás `update_max_txn_fee` ni `update_max_callback_txn_fee`. Si el gas de la red Supra sube por encima del `default_max_txn_fee` inicial (1 SUPRA), los callbacks de `fulfill_randomness` dejarán de ejecutarse permanentemente sin forma de subir el tope de comisión.
- **Si `@no_loss_lottery` es una cuenta EOA cuya llave conserva el deployer original:** Aunque `state.admin` se transfiera a un multisig/DAO mediante `transfer_admin`, el EOA deployer conserva poder unilateral perpetuo para pausar el módulo en dVRF (`deposit::disable_module<LotteryClient>`), drenar la suscripción de gas VRF (`deposit::withdraw_fund`), o actualizar el bytecode del paquete si no se publicó como `immutable`.

#### Recomendación
- Antes de Mainnet, definir explícitamente la custodia de `@no_loss_lottery`:
  - Si `@no_loss_lottery` es cuenta multisig de gobernanza, mantenerla sincronizada con `state.admin` y congelar la política de upgrade cuando corresponda.
  - Si se despliega bajo Resource Account, almacenar el `SignerCapability` del paquete (si se publica vía factory) y exponer wrappers autenticados por `assert_admin` hacia `deposit::update_max_txn_fee` y `deposit::update_max_callback_txn_fee<LotteryClient>`.

---

### [MED-02] Valuación Estática al Precio Histórico de Depósito ("One-Way Ticket Ratchet")

- **Severidad:** 🟠 Media
- **Ubicación:** `sources/no_loss_lottery.move` L435–L460 (`to_tickets`, `asset_price_usd`), L477–L507 (`position_upsert`, `position_reduce`), L880–L883 (`deposit_fa_for`).

#### Descripción
Los tickets se calculan en USD en el instante del depósito (`asset_price_usd`) y quedan grabados de forma estática en `AssetPosition.tickets` y en el árbol de Fenwick; en los retiros (`position_reduce`) se queman a prorrata de `deposit_amount`.

#### Impacto Económico
Cuando conviven activos volátiles (ej. `iSUPRA`, `iETH`) y estables (`iUSDT`) en el mismo pozo de sorteo:
- **Si el precio del activo sube:** El usuario puede ejecutar `withdraw_iasset` seguido de `deposit_iasset` para re-acuñar sus tickets al nuevo precio más alto (asumiendo 1 época en `pending`).
- **Si el precio del activo cae:** El usuario simplemente **no retira** y conserva indefinidamente sus tickets acuñados al precio máximo histórico, manteniendo una probabilidad de ganar desproporcionada respecto al valor real de su colateral y al rendimiento PoEL que aporta frente a nuevos depositantes o depositantes de stablecoins.
- **Mechas de corto plazo:** Al usar precio spot (con ventana de obsolescencia `MAX_ORACLE_STALENESS_MS = 15 min`), depositar durante un pico transitorio de precio fija permanentemente una tasa elevada de tickets por token.

#### Recomendación
Si se mantiene este diseño para preservar la complejidad $O(\log N)$ sin re-indexar el árbol de Fenwick por activo:
1. Documentar explícitamente en la UI y términos del protocolo que los tickets reflejan el valor USD al momento del depósito.
2. Evaluar si conviene separar pozos por familia de volatilidad o aplicar factores de peso conservadores si se listan activos altamente volátiles junto a stablecoins.

---

### [MED-03] Bloqueo Permanente de `SupraCoin` Enviados Directamente a la Bóveda y Imposibilidad de Patrocinar Premios Iniciales

- **Severidad:** 🟠 Media
- **Ubicación:** `sources/no_loss_lottery.move` L154–L156, L743–L757 (`pay_prize`), L1057–L1058 (`draw`), L1326–L1332 (`get_prize_accounting`).

#### Descripción
1. `state.prize_pool` **únicamente** aumenta con el retorno de `harvest_vault_rewards(state)` dentro de `draw()` (L1058).
2. `pay_prize` limita el pago a `min(state.prize_pool, coin::balance<SupraCoin>(state.vault_address))` (L747).
3. Aunque `get_prize_accounting()` (L1326) comenta `// Vault SUPRA balance split: prize_pool (rewards) vs fee surplus`, **no existe ninguna función** en `no_loss_lottery` para patrocinar/inyectar premios en `state.prize_pool` ni para rescatar excedentes de `SupraCoin` (`supra_balance - state.prize_pool`).

#### Impacto
- Debido al ciclo de maduración de PoEL, en el primer `draw()` solo se ejecuta `claim_rewards` (`withdrawn = 0`), por lo que las primeras rondas no tienen rendimiento maduro (`DrawSkipped`). Si el equipo o la DAO transfiere `SupraCoin` a `vault_address` para patrocinar un jackpot de lanzamiento, **`state.prize_pool` seguirá siendo `0` y esos `SupraCoin` quedarán bloqueados para siempre en `vault_address`** (ni se sortean ni pueden retirarse).

#### Recomendación
Agregar una función `public entry fun sponsor_prize_pool(funder: &signer, amount: u64)` que transfiera `SupraCoin` de `funder` a `state.vault_address` e incremente `state.prize_pool = state.prize_pool + amount` emitiendo un evento `PrizeSponsored`. Adicionalmente, medir en `harvest_vault_rewards` el delta real `coin::balance<SupraCoin>(state.vault_address)` antes y después de `poel::withdraw_rewards` (igual que hace `deposit_fa_for` con `received`).

---

### [LOW-01] `to_tickets` Hardcodea `ASSET_DECIMALS = 8` e Ignora `iAsset::preview_redeem`

- **Severidad:** 🟡 Baja
- **Ubicación:** `sources/no_loss_lottery.move` L60, L435–L438 (`to_tickets`), L880–L881 (`deposit_fa_for`).

#### Descripción
1. `to_tickets` utiliza la constante fija `ASSET_DECIMALS = 8` en vez de leer `fungible_asset::decimals(iasset_metadata)` o validar `assert!(fungible_asset::decimals(iasset_metadata) == 8, ...)`.
2. En `dfmm_framework::iAsset` (`iAsset.move` L716, L980–L989, L1950–L1951), `get_asset_price(asset)` devuelve el precio del **activo subyacente** (`pair_id`), mientras que `1` unidad de `iAsset` equivale a `iAsset::preview_redeem(1e8, asset)` unidades del subyacente (`deposited_asset_supply / iasset_extended_supply`). Si en algún momento la tasa de cambio interna del `iAsset` en PoEL diverge de 1:1, `to_tickets(received, ...)` sobre/sub-valuará los tickets frente a `to_tickets(iAsset::preview_redeem(received, iasset_metadata), ...)`.

#### Recomendación
Validar explícitamente `fungible_asset::decimals(iasset_metadata)` (o usar sus decimales reales en `total_dec`, verificando `total_dec >= TICKET_DECIMALS`) y convertir `received` mediante `iAsset::preview_redeem(received, iasset_metadata)` antes de calcular `to_tickets`.

---

### [LOW-02] Redondeo hacia Abajo (`floor`) en `position_reduce` Favorece Retiros Parciales en `< 1` Ticket por Llamada

- **Severidad:** 🟡 Baja
- **Ubicación:** `sources/no_loss_lottery.move` L494–L507 (`position_reduce`).

#### Descripción
`position_reduce` calcula:
```move
let removed = math128::mul_div(entry.tickets, (amount as u128), (entry.deposit_amount as u128));
```
Al truncar hacia abajo, un usuario que deposita `100` unidades de un activo de \$1.00 (`1` ticket) y retira `99` unidades obtiene `removed = floor(99 / 100) = 0`, recuperando el 99% de su capital y conservando `1` ticket respaldado por `1` unidad de polvo. Algebraicamente, dado que $x - \lfloor x \rfloor < 1$, la ganancia máxima está estrictamente acotada a **`< 1` ticket (`< $0.000001` USD) por llamada a `withdraw_iasset`**, lo cual es menor que el costo de gas de la transacción. Aun así, en contabilidad de bóvedas los retiros deben redondear en contra del usuario (`ceil`).

#### Recomendación
Redondear `removed` hacia arriba (`ceil`) en retiros parciales:
```move
let num = entry.tickets * (amount as u128);
let den = (entry.deposit_amount as u128);
let removed = if (amount == entry.deposit_amount) {
    entry.tickets
} else {
    let ceil_rm = (num + den - 1) / den;
    if (ceil_rm >= entry.tickets) { entry.tickets } else { ceil_rm }
};
```
*(Nota: si `removed == entry.tickets` mientras `entry.deposit_amount > amount`, debe exigirse retirar el remanente completo de polvo o mantener al menos 1 ticket si se preserva el invariante `deposit_amount > 0 => tickets > 0`).*

---

### [LOW-03] `can_draw()` Ignora `E_PENDING_ACTIVATION_REMAINING` y Falta Vista del Estado de `pending_queue`

- **Severidad:** 🟡 Baja
- **Ubicación:** `sources/no_loss_lottery.move` L1053–L1054 (`draw`), L1234–L1242 (`can_draw`).

#### Descripción
`can_draw()` devuelve `true` en cuanto se cumple el intervalo de tiempo y existen tickets activos o pendientes, sin comprobar si hay más de `MAX_DRAW_ACTIVATION_BATCH` (200) entradas maduras o pendientes de limpiar en `state.pending_queue`. Además, no existe ninguna función `#[view]` que exponga `queue_head`, `queue_tail` o si hace falta llamar a `activate_pending_tickets` antes de `draw()`. Un bot keeper o el botón de emergencia de la UI que confíe en `can_draw() == true` fallará con `E_PENDING_ACTIVATION_REMAINING`.

#### Recomendación
Exponer una vista `#[view] public fun get_pending_queue_status(): (u64, bool)` que devuelva `state.queue_tail - state.queue_head` y si la cabeza de la cola tiene entradas maduras/obsoletas pendientes, para que el keeper ejecute `activate_pending_tickets(200)` hasta vaciar el lote antes de invocar `draw()`.

---

### [LOW-04] `get_rewards_maturity_seconds()` Puede Abortar por `EINVALID_EPOCH` en `iAsset::get_withdraw_timer_for_user`

- **Severidad:** 🟡 Baja
- **Ubicación:** `sources/no_loss_lottery.move` L1225–L1232 (`get_rewards_maturity_seconds`); `dfmm_framework::iAsset` L1638.

#### Descripción
`get_rewards_maturity_seconds()` invoca `iAsset::get_withdraw_timer_for_user(state.vault_address)` siempre que `withdrawable > 0 && epoch > 0`. Internamente, `iAsset::get_epoch_timer_impl` ejecuta:
```move
assert!(event_epoch > number_of_epoch_in_cycle, error::invalid_state(EINVALID_EPOCH));
```
En redes de prueba recién iniciadas donde `framework_epoch() <= number_of_epoch_in_cycle`, esta vista abortará al ser consultada por el frontend. Además, si las recompensas ya maduraron (`iAsset::is_reward_withdrawable(state.vault_address) == true`), es innecesario invocar el timer interno.

#### Recomendación
Añadir `if (iAsset::is_reward_withdrawable(state.vault_address)) return 0;` antes de llamar a `get_withdraw_timer_for_user`, y verificar `framework_epoch()` frente a la configuración de ciclo si se usa en entornos devnet/testnet tempranos.

---

### [LOW-05] Configuración de `min_fee` y Guardas Cruzadas en `flash_loan.move`

- **Severidad:** 🟡 Baja
- **Ubicación:** `sources/flash_loan.move` L31, L103–L189, L195–L219.

#### Descripción
1. **Sin cota superior en `min_fee`:** En `set_flash_loan_config`, `fee_bps` está acotado por `MAX_FEE_BPS = 500` (5%), pero `min_fee: u64` no tiene cota superior. Un error de configuración con demasiados decimales deshabilitaría de facto los préstamos pequeños o provocaría overflow aritmético en `borrowed_amount + fee_amount` (L153).
2. **`min_fee` global independiente del activo:** `DEFAULT_MIN_FEE = 1_000` (a 8 decimales, `0.00001` unidades) representa \$0.0000001 en `iSUPRA` (\$0.01), pero \$1.00 en `iWBTC` (\$100,000).
3. **Ausencia de flag `active_loan` en `GlobalState`:** Aunque `repay` protege el balance de la bóveda correctamente, almacenar o consultar `!flash_loan::is_loan_active()` en `deposit_fa_for`, `withdraw_iasset` y `draw` cerraría por completo cualquier superficie de composición cruzada durante un flash loan activo.

---

### [INFO-01] Desfase Crítico entre el Código Actual y la Documentación del Paquete (`.md`)

- **Severidad:** 🔵 Informativa
- **Ubicación:** `LOTTERY_LIFECYCLE_ARCHITECTURE.md`, `NO_LOSS_LOTTERY_UIX_SPEC.md`.

#### Discrepancias Detectadas
Los dos documentos de especificación dentro de `no_loss_lottery/` describen una versión anterior del contrato y contradicen el comportamiento real en puntos críticos para frontend y keepers:

| Aspecto | Documentación (`.md`) | Código Real (`sources/*.move`) |
| :--- | :--- | :--- |
| **Módulo y dirección** | `no_loss_lottery::lottery` (`0x7e99...`) | `no_loss_lottery::no_loss_lottery` (`0x3380...`) |
| **Destino de fees de Flash Loan** | Quedan en la bóveda en `iAsset` generando más yield PoEL para el sorteo y se retiran con `withdraw_protocol_fees` | `flash_loan::repay` (L168–L171) extrae el fee inmediatamente y lo transfiere directo a `fee_recipient` (`@HOGL`); **no** incrementa el yield ni el pozo |
| **Retiros de usuario** | Asíncronos en 2 pasos (`request_withdraw` + espera de 48–72h + `complete_withdraw` + `get_pending_redeems`) | Instantáneos en 1 click (`withdraw_iasset`), salvo durante los segundos de `awaiting_randomness` |
| **Harvest de PoEL** | Función pública `harvest()` / `can_harvest()` ejecutada por un keeper 48–72h antes de `draw()` | No existe `harvest()` público; está integrado en `draw()` (`harvest_vault_rewards`), operando en pipeline (la ronda $N$ reclama el yield que se cobrará y sorteará en la ronda $N+1$) |
| **1-Click ZAP** | `deposit_with_buffer_coin` / `deposit_supra` dentro del módulo de lotería | Separado en el paquete externo `zap_router_lottery` componiendo sobre `deposit_fa_for` |
| **Rescate de VRF atascado** | Solo `admin` vía `reset_randomness()` tras 24h | Incluye también rescate *permissionless* `cancel_stalled_draw()` tras `VRF_TIMEOUT_SEC = 3_600` (1 hora) |

Actualizar ambos documentos evitará errores de integración en el frontend y en la automatización del keeper.

---

### [INFO-02] Dependencias Git No Fijadas por Hash, Cobertura de Tests en `flash_loan` y Helper `register_deposit`

- **Severidad:** 🔵 Informativa
- **Ubicación:** `Move.toml` L12–L30; `sources/flash_loan.move`; `sources/no_loss_lottery.move` L783.

#### Detalles
1. **Reproducibilidad de `Move.toml`:** Todas las dependencias externas apuntan a ramas mutables (`rev = "dev"` en `SupraFramework` y `rev = "main"` en `SupraVrf`, `dfmm_framework` y `dvrf_manager`). Antes de congelar el release para Mainnet, deben fijarse a hashes de commit SHA-1 exactos (y apuntar a los subdirectorios de `mainnet` en lugar de `testnet`).
2. **Cobertura de pruebas unitarias:**
   - `flash_loan.move` no cuenta con ningún `#[test]` (deberían probarse préstamo máximo 90%, cobro de `min_fee` vs `fee_bps`, rechazo durante `awaiting_randomness`, rechazo cuando `flash_loans_enabled == false`, e intento de `repay` insuficiente o con otro `Metadata`).
   - En `no_loss_lottery.move` conviene agregar tests unitarios para `withdraw_iasset` con múltiples activos mezclando tickets `active` y `pending`, `pay_prize`, y los casos de regresión de **HIGH-01** (limpieza por lotes de miles de entradas `!live`).
3. **Encapsulamiento de `register_deposit`:** Actualmente `register_deposit` recibe `tickets: u128` como argumento únicamente para facilitar los tests unitarios sin mockear el oráculo PoEL. Renombrarla a `register_deposit_unchecked` (o mover el cálculo `asset_price_usd` + `to_tickets` a `register_deposit` y dejar `#[test_only] fun register_deposit_for_test`) evita que futuras funciones internas puedan registrar depósitos omitiendo accidentalmente el oráculo.

---

## 4. Plan de Remediación Priorizado (Checklist Pre-Mainnet)

1. **[Bloqueante — HIGH-01]** Acotar las iteraciones totales (incluyendo entradas `!live`) en `activate_pending_batch_internal` para eliminar el vector de DoS por `OUT_OF_GAS`.
2. **[Bloqueante — HIGH-02]** Establecer un depósito mínimo en micro-USD (`min_deposit_tickets`, p. ej. \$1.00 = `1_000_000` tickets) para impedir el agotamiento de `FENWICK_SIZE` y el spam de `pending_queue` con polvo.
3. **[Recomendado — MED-01 / MED-03]** Definir la custodia del signer `@no_loss_lottery` respecto a `supra_addr::deposit` y añadir `sponsor_prize_pool` para poder financiar premios promocionales sin bloquear `SupraCoin` en la bóveda.
4. **[Recomendado — LOW-01..05]** Incorporar `iAsset::preview_redeem` + chequeo de decimales en `to_tickets`, redondeo `ceil` en `position_reduce`, vista `get_pending_queue_status()` para keepers, guarda en `get_rewards_maturity_seconds()`, y cota a `min_fee` en `flash_loan.move`.
5. **[Higiene — INFO-01..02]** Sincronizar `LOTTERY_LIFECYCLE_ARCHITECTURE.md` y `NO_LOSS_LOTTERY_UIX_SPEC.md` con el contrato actual, fijar commits SHA en `Move.toml` y añadir suite de tests para `flash_loan.move`.
