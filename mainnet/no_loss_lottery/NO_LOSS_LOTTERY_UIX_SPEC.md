# No-Loss Lottery · Especificación de Ciclo de Vida, Tiempos y UI/UX

> Fuente: `D:\Iassets\no_loss_lottery` (contrato completado sobre PoEL/iAssets de Supra).
> Este documento es la referencia oficial para el diseño de la interfaz.
> Dirección del módulo: `no_loss_lottery::lottery`
> Package: `0x7e998758d3647818abf817b9719789b29005850236ab1b877002075d4b6ac44b`

---

## 1. La promesa del producto (mensaje central para la UI)

**"Tu principal nunca se sortea ni se pierde. Solo el rendimiento que genera se convierte en el premio."**

- El premio = yield cosechado semanalmente + fees de flash loans.
- El principal del usuario está en iAssets dentro del vault; solo él puede moverlo (vía retiro).
- Perder un sorteo NO cuesta nada.

---

## 2. Anatomía de un round (semana tipo)

```
         LUN 12:00 UTC              resto de la semana                LUN siguiente
┌────────────────────────────────┬───────────────────────────────────┬──────────────
│  draw(): premio sale del vault │  depósitos entran → tickets       │  draw() N+1
│  dVRF callback (segundos):     │  PENDING (~48h hasta mint real    │
│   • ganador cobra TODO el      │   y empezar a rendir)             │
│     balance SUPRA acumulado    │  workers: harvest nuevo ciclo     │
│   • pending → ACTIVE           │  retiros solicitados se completan │
└────────────────────────────────┴───────────────────────────────────┴──────────────
```

Reglas que la UI debe comunicar:

1. Los tickets se **ven al instante** al depositar (misma tx), pero quedan `PENDING`.
2. Los tickets pasan a `ACTIVE` en el rollover del próximo sorteo → participan desde el sorteo **siguiente** a su activación.
3. El premio se paga automáticamente al winner en segundos. Nadie "reclama".

---

## 3. Línea de tiempo pre-sorteo (T− = tiempo hasta el draw)

```
T−7d        T−6d…T−4d           T−3d            T−72h…T−0              T−5min   T−0        T+segundos
 │            │                  │                │                      │        │            │
 ▼            ▼                  ▼                ▼                      ▼        ▼            ▼
Draw N     Yield acumula      Harvest          ESPERA LOCKUP          Check    Draw N+1    Callback
(paga y    en pools de        (claim de        (cycle change debe     can_()   (premio +   dVRF: paga
 rollover) delegación         rewards)         superar al harvest)             VRF req)    ganador
```

| # | Fase | Duración | Quién | Nota UI |
|---|---|---|---|---|
| 0 | Acumulación de yield | continua, toda la semana | nadie (staking) | mostrar "premio estimado" creciendo |
| 1 | Riego PoEL (`allocate_rewards`/`distribute_rewards`) | diaria, tx de segundos | worker automático | invisible |
| 2 | Harvest (`lottery::harvest`) | tx de segundos | worker automático | invisible |
| 3 | Espera lockup de delegación | **24–72 h** (cuello de botella) | nadie (maduración) | invisible |
| 4 | Pre-vuelo `can_draw()` | T−5 min | worker | invisible |
| 5 | Draw (`lottery::draw`) | 1 tx | worker, LUN 12:00 UTC | banner "¡Sorteo en curso!" |
| 6 | Callback dVRF | segundos–minutos | nodos Supra | pantalla de resultado |

**Timeout operativo:** si a las 24 h no llegó el callback, el admin resetea y se reintenta. La UI puede asumir que el máximo de "sorteo en curso" es <24 h.

---

## 4. Tiempos que vive el usuario (tabla canónica)

| Qué | Cuánto | Mensaje sugerido |
|---|---|---|
| Ver tus tickets tras depositar | instantáneo | "Tienes X boletos ✓" |
| Yield corriendo sobre tu depósito | ~48 h | "Tu depósito empieza a generar en ~48 h" |
| Tickets activos para competir | ≤7 días | "Entra al sorteo del [fecha]" |
| Primera participación real | peor caso 14 días | calcular con `get_draw_schedule()` |
| Ganar → premio en wallet | segundos, automático | evento `WinnerSelected` |
| Retiro solicitado → fondos | horas–3 días | "En proceso, llega antes del [fecha]" |
| Bloqueo puntual de retiros | minutos (durante callback) | reintento automático |

---

## 5. Escenarios de usuario (casos para diseñar)

### 🟢 A. Depositante permanente (caso base)
Deposita → ve tickets ya mismo → participan desde el 2º sorteo → sigue acumulando odds cada semana sin hacer nada.

### 🏆 B. Ganador
El callback dVRF le transfiere TODO el premio directo al wallet. Cero clicks. Su principal sigue jugando. Momento ideal para confetti + share.

### 🟡 C. Retiro temprano
1 click (`request_withdraw`) → estado "en proceso" → worker completa → fondos llegan solos (horas–3 días). Coste: solo fees de entrada/salida de PoEL.

### 🔒 D. Retiro durante sorteo
Revert con código 12 (`EWITHDRAWALS_LOCKED`). Duración: minutos. La UI debe reintentar tras escuchar `RoundRolledOver`/`WinnerSelected`.

### ⚪ E. Depósito durante sorteo
Permitido e inocuo: tickets van a PENDING, el snapshot ya estaba tomado.

### ⚡ F. Flash-loaner
No es jugador; paga 0.05% (mín 1000 unidades) que engorda futuros premios.

### 🛠️ G. Bordes operativos
| Situación | Comportamiento |
|---|---|
| Sorteo con 0 tickets activos | premio se arrastra al próximo round |
| Oráculo sin configurar | depósito revierte ANTES de mover fondos |
| TVL diminuto (<10 SUPRA yield) | premio crece lento hasta superar umbral PoEL |
| Multi-activo | posición por asset; retiro por asset independiente |

### ❓ ¿Qué puede perder un usuario realmente?
1. Fees de entrada/salida de PoEL (pequeños, denominados en iAsset).
2. ~48 h de coste de oportunidad estructural.
3. Riesgo de contrato (lotería + PoEL + bridge subyacente).
Nunca pierde principal por "perder el sorteo".

---

## 6. API del contrato para el frontend

### 6.1 Views (lectura, sin gas)

```move
get_lottery_state(): (epoch: u64, total_active: u128, total_pending: u128,
                      awaiting_randomness: bool, flash_loans_enabled: bool,
                      last_harvest_epoch: u64, prize_pool: u64)

get_user_tickets(user): (active: u128, pending: u128)

get_user_positions(user): (assets: vector<Object<Metadata>>,
                           amounts: vector<u64>,      // en unidades iAsset (8 dec)
                           tickets: vector<u128>)

get_pending_redeems(user): (assets, iasset_amounts, request_epochs)

get_supported_assets(): vector<Object<Metadata>>
get_vault_address(): address
get_draw_schedule(): (last_draw_ts, min_interval_sec, next_eligible_ts)

can_harvest(): bool          // uso interno del worker
can_draw(): bool             // true ⇒ próximo sorteo habilitado

preview_tickets(fa_metadata, base_amount): u128      // simulador de boletos
get_win_probability_bps(user): u64                   // odds actuales en puntos base
```

### 6.2 Entradas del usuario (pagan gas, firman)

```move
deposit_supra(amount)                                  // 1 click
deposit_fa(fa_metadata, amount)                        // 1 click (otros colaterales FA)
request_withdraw(fa_metadata, iasset_amount)           // 1 click
```

### 6.3 Automáticos (workers permissionless)

```move
harvest()                          // keeper
draw()                             // keeper, respeta intervalo semanal
fulfill_randomness(...)            // nodos dVRF de Supra (NO invocable por humanos)
complete_withdraw(user, fa_metadata)  // keeper finaliza retiros
claim_minted(fa_metadata)             // keeper materializa premints (~48 h post-depósito)
```

> Normalmente la UI nunca los muestra. Excepción: botones de emergencia si el worker
> falla → ver sección **9-bis**.

### 6.4 Admin (multisig esperado)

```move
set_oracle_pair_id(iasset, pair_id)
set_flash_loans(enabled)
reset_randomness()          // solo si callback VRF se pierde (<24 h ventana)
set_draw_interval(sec)      // default 604800 = 7 días
```

---

## 7. Eventos a indexar (para feed/historial/notificaciones)

| Evento | Campos | Uso en UI |
|---|---|---|
| `Deposited` | user, asset, base_amount, expected_iasset, tickets | historial + toast éxito |
| `WithdrawRequested` | user, asset, iasset_amount, tickets_removed | estado "retiro en proceso" |
| `WithdrawCompleted` | user, asset | notificación "fondos recibidos" |
| `MintClaimed` | asset, amount | actualizar "yield activo" |
| `HarvestClaimed` | epoch | telemetría interna |
| `DrawRequested` | epoch, prize_pool | abrir pantalla de sorteo |
| `WinnerSelected` | epoch, winner, prize | 🎉 pantalla ganador / notificación push si soy yo |
| `RoundRolledOver` | new_epoch, activated_tickets | refrescar estado de tickets |
| `FlashLoanBorrowed/Repaid` | asset, amount(s) | opcional (transparencia) |
| `OraclePairSet` | asset, pair_id | admin log |

---

## 8. Códigos de error (mapear a mensajes amigables)

| Código | Nombre | Mensaje UI sugerido |
|---|---|---|
| 2 | `EZERO_AMOUNT` | "El monto debe ser mayor a cero" |
| 3 | `EORACLE_PAIR_NOT_SET` | "Activo aún no soportado" |
| 4 | `EINSUFFICIENT_POSITION` | "Saldo insuficiente en tu posición" |
| 8 | `EVRF_NOT_EXPECTED` | "Sorteo ya en curso/finalizado, recarga" |
| 10 | `ELOCKUP_NOT_PASSED` | "Retiro aún madurando, falta poco" |
| 11 | `ENO_PENDING_REDEEM` | "No tienes retiros pendientes" |
| 12 | `EWITHDRAWALS_LOCKED` | "Sorteo en curso — reintentamos en unos minutos" |
| 14 | `EDRAW_TOO_EARLY` | interno (worker) |

Códigos 1, 5, 6, 7, 9, 13: administrativos/internos, no deberían alcanzarse desde la UI.

---

## 9. Estados de la UI por acción

### Depositar
```
[Form monto] → preview_tickets() muestra boletos estimados
→ firmar deposit_supra/deposit_fa
→ éxito: toast "X boletos · entran al sorteo del {next_eligible_ts}"
→ badge persistente: "rendimiento activo en ~48 h"
```

### Panel de usuario
```
Tickets: ACTIVE (participan este lunes) | PENDING (entran el {fecha})
Odds: get_win_probability_bps()/100 como %
Premio actual: get_lottery_state().prize_pool
Próximo sorteo: get_draw_schedule().next_eligible_ts
```

### Retirar
```
[Seleccionar asset + monto] → firmar request_withdraw
→ estado "EN PROCESO" (leer get_pending_redeems)
→ polling del evento WithdrawCompleted (o worker push) → "¡Fondos entregados!"
→ si revierte con código 12: cola de reintento automático post-sorteo
```

### Día de sorteo (lunes 12:00 UTC)
```
11:55 banner countdown → 12:00 "Sorteo en curso 🎲"
→ WinnerSelected: si soy yo → celebración; si no → "Premio de $X para 0x…"
→ RoundRolledOver: refrescar tickets ACTIVE/PENDING
```

---

## 9-bis. Plan B — botones de emergencia si el worker se cae

Las funciones del worker (`harvest`, `draw`, `complete_withdraw`, `claim_minted`) son
**permissionless**: cualquier wallet puede ejecutarlas. La UI puede ofrecer autoservicio
cuando detecte que la automatización no actuó. El usuario paga su propio gas (~centavos).

### Matriz de detección → acción

| Estado detectado (views, sin gas) | Botón | Función que dispara | Si se adelanta |
|---|---|---|---|
| `get_pending_redeems(user)` no vacío **y** `get_cycle_data() > request_epoch` | "Finalizar mi retiro ahora" | `complete_withdraw(my_addr, asset)` | revert código 10 → mostrar "aún madurando" |
| Pasó el horario del sorteo **y** `can_draw() == true` | "Ejecutar sorteo ahora" | `draw()` | revert código 14/9 → ocultar botón |
| `can_harvest() == true` **y** `!can_draw()` | (avanzado) "Reclamar rendimiento" | `harvest()` | inofensivo |
| Depósito con premint sin materializar (>48 h) | (avanzado) "Activar rendimiento" | `claim_minted(asset)` | inofensivo |

`get_cycle_data()` = view pública de PoEL: `dfmm_framework::iAsset::get_cycle_data()`.

### Reglas de diseño para estos botones

1. **Nunca visibles por defecto** — aparecen solo cuando la condición del worker lleva
   X horas incumplida (ej.: retiro pendiente >24 h, sorteo >2 h tarde).
2. Copys honestos sobre el gas: "Ejecutar ahora (pagas una pequeña comisión de red)".
3. Tras ejecutar, la UI vuelve al flujo normal (polling del evento correspondiente).
4. Estos botones son **idempotentes en la práctica**: si el worker ya actuó, las
   condiciones dejan de cumplirse y los botones desaparecen solos.

### Excepción que NO tiene botón

`fulfill_randomness` exige prueba criptográfica dVRF válida — ningún humano puede
invocarlo manualmente. Si un callback se pierde (raro), la única recuperación es
admin: `reset_randomness()` + nuevo `draw()`. Ventana esperada de resolución: <24 h.

### Nota de infraestructura

El protocolo **no requiere base de datos ni indexador** para operar: el worker descubre
todo por views (`get_pending_redeem_users`, `get_supported_assets` + vistas PoEL) y la
UI pinta todo por views. Un indexer solo aportaría valor futuro (feeds históricos,
push notifications); los eventos son consultables directo contra el full-node RPC.

---

## 10. Parámetros vigentes (referencia rápida)

| Parámetro | Valor |
|---|---|
| Cadencia de sorteo | semanal (604800 s), slot lunes 12:00 UTC |
| Fee flash loan | 0.05%, mínimo absoluto 1000 unidades |
| Decimales de tickets | micro-USD (10⁻⁶) |
| VRF | 1 número, 1 confirmación |
| Epochs PoEL | lockup cycle = 3 epochs (~72 h con epoch de 24 h — confirmar on-chain) |

---

*Documento generado desde la revisión del código en `D:\Iassets\no_loss_lottery\sources\lottery.move`. Ante cualquier divergencia, el código manda.*
