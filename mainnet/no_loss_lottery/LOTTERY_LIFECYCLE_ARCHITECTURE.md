# Arquitectura y Ciclo de Vida: No-Loss Lottery & Ecosistema Hoglet

Este documento detalla el ciclo de vida completo, flujo de fondos, interacción entre contratos y modelo de estados para la **No-Loss Lottery** en la red Supra, integrando **PoEL (Proof of Efficient Liquidity)**, el **Hoglet Inventory Buffer**, el **Flash Loan Router** y el oráculo **Supra dVRF**.

---

## 1. Visión General del Pipeline

```mermaid
flowchart TD
    subgraph Usuarios y Jugadores
        U1[Usuario con $SUPRA / BaseCoin]
        U2[Usuario con iAsset]
    end

    subgraph Entrada al Protocolo
        B[Hoglet Inventory Buffer]
        L[No-Loss Lottery Vault]
    end

    subgraph Rendimiento & Staking
        P[PoEL - Proof of Efficient Liquidity]
    end

    subgraph Sorteo Criptográfico
        K[Keeper / Bot Autónomo]
        VRF[Supra dVRF Nodes]
    end

    subgraph Liquidez Externa
        FLR[Flash Loan Router]
    end

    subgraph Resultados
        W[Ganador del Sorteo]
        DAO[Tesorería Hoglet DAO]
    end

    %% Flujo de Depósito
    U1 -->|1-Click ZAP| B
    B -->|Entrega iAsset atómico| L
    U2 -->|Depósito directo de iAsset| L
    L -->|iAssets generan yield| P

    %% Flujo Flash Loans
    FLR -->|1. Pide iAsset con Hot Potato| L
    FLR -->|2. Arbitraje / Liquidación| FLR
    FLR -->|3. Devuelve Principal + Fee 0.05%| L
    L -.->|Retiro de Fees acumulados| DAO

    %% Flujo de Sorteo
    K -->|1. harvest: claim rewards| P
    P -->|2. Maduración de ciclo de lockup| P
    K -->|3. draw: withdraw_rewards en $SUPRA| P
    P -->|Entrega $SUPRA al Vault| L
    K -->|4. Solicita aleatoriedad| VRF
    VRF -->|5. fulfill_randomness con firma| L
    L -->|6. Paga 100% del premio en $SUPRA| W
    L -->|7. Rollover O 1 : Pending a Active| L
```

---

## 2. Los Cuatro Pilares del Sistema

### Pilar 1: Depósito Dual (Fácil vs. Avanzado)
1. **Modo 1-Click ZAP (Vía Hoglet Buffer)**:
   - El jugador promedio posee `$SUPRA` (o monedas base), no `iAsset`.
   - El usuario llama a `deposit_with_buffer_coin<SupraCoin>` en la Lotería.
   - La Lotería (que está en la whitelist del Buffer) interactúa con `hoglet_buffer::manager::exchange_coin_for_launch`.
   - El Buffer recibe `$SUPRA` y entrega inmediatamente el `iAsset` físico a la bóveda de la Lotería.
   - El usuario recibe sus tickets `PENDING` en la misma transacción. **Cero fricción.**
2. **Modo Nativo (iAsset directo)**:
   - Diseñado para usuarios avanzados o protocolos que ya tienen `iAsset` en su poder.
   - Llama a `deposit_iasset`, transfiriendo el `iAsset` a la bóveda y acreditando los tickets.

---

### Pilar 2: Ciclo de Vida Semanal del Sorteo (Epoch Lifecycle)

Un sorteo (Epoch) sigue un cronograma semanal predecible:

```
Día 0 (Lun)        Días 1 a 4 (Mar-Vie)     Día 5 (Sáb)           Día 7 (Lun 12:00 UTC)
┌─────────────────┬────────────────────────┬─────────────────────┬───────────────────────────┐
│ Sorteo N        │ Acumulación de Yield   │ Harvest de PoEL     │ Draw & Callback dVRF      │
│ Rollover de     │ Depósitos entran en    │ keeper ejecuta      │ 1. draw() toma premio     │
│ tickets         │ estado PENDING.        │ harvest()           │ 2. VRF elige ganador      │
│ ganadores cobran│ Flash loans pagan fees │ Ciclo lockup inicia │ 3. Premio pagado directo  │
│ premio al instante│                      │ de 24 a 48 horas    │ 4. Epoch avanza (N+1)     │
└─────────────────┴────────────────────────┴─────────────────────┴───────────────────────────┘
```

#### Fases de Ejecución:
1. **Fase 1: Harvest (`harvest`)**:
   - Acción *permissionless* ejecutada por un bot keeper (ej. cada viernes/sábado).
   - Llama a `poel::update_rewards` y `poel::claim_rewards`.
   - Registra `last_harvest_claim_epoch = framework_epoch()`.
2. **Fase 2: Maduración de Ciclo (Lockup de Delegación)**:
   - PoEL requiere que el ciclo de delegación avance para que los fondos pasen a estado retirable (`iAsset::get_cycle_data() > last_harvest_claim_epoch`).
3. **Fase 3: Sorteo (`draw`)**:
   - Una vez transcurrido el intervalo (`min_draw_interval_sec`, 7 días por defecto) y superada la maduración:
   - Llama a `poel::withdraw_rewards`, depositando el pozo en `$SUPRA` directamente en la cuenta recurso de la Lotería.
   - Envía solicitud de aleatoriedad a Supra dVRF: `supra_vrf::rng_request_v2`.
   - Marca `awaiting_randomness = true` (bloqueando retiros temporalmente para evitar arbitraje del snapshot).
4. **Fase 4: Callback de VRF (`fulfill_randomness`)**:
   - Los nodos descentralizados de Supra entregan el número aleatorio criptográfico con su prueba de firma.
   - El contrato valida la firma con `supra_vrf::verify_callback`.
   - Se selecciona al ganador proporcionalmente a sus tickets activos.
   - Se transfiere el 100% del balance de `$SUPRA` al ganador (`primary_fungible_store::deposit(winner, fa)`).
   - Se ejecuta el **Rollover `O(1)`** avanzando el Epoch.

---

### Pilar 3: Escalabilidad y Lazy Rollover (`O(1)`)

#### El Problema Resuelto:
En la versión inicial, `rollover_round` recorría todas las cuentas pendientes en un bucle `while`:
- Si había 2,000 usuarios pendientes, la transacción consumía todo el gas de la red y abortaba el callback de VRF, congelando los retiros.

#### La Solución `O(1)` (Lazy Epoch Rollover):
1. **A nivel Global**:
   - Al cerrar el sorteo, la activación global se computa en una sola operación de tiempo constante:
     ```move
     state.total_tickets_active = state.total_tickets_active + state.total_tickets_pending;
     state.total_tickets_pending = 0;
     state.current_epoch = state.current_epoch + 1;
     ```
   - **¡Cero bucles! Consumo de gas plano.**
2. **A nivel de Usuario**:
   - Cada usuario registra su `activated_epoch` o sus tramos de tickets.
   - Si `current_epoch > user_deposit_epoch`, el sistema reconoce sus tickets como activos al consultar o interactuar.

---

### Pilar 4: Flash Loans y Revenue del Protocolo

El módulo expone flash loans mediante el patrón **Hot Potato** (`FlashLoanReceipt` sin abilities `drop`, `store`, `copy`, `key`):

```move
// 1. Préstamo
let (fa, receipt) = lotto::flash_loan_iasset(metadata, amount);

// 2. Operación del Flash Loan Router (arbitraje, liquidación, etc.)
...

// 3. Devolución obligatoria en la misma transacción (amount + fee)
lotto::repay_flash_loan(fa_returned, receipt);
```

#### Flujo Económico de las Comisiones:
1. La comisión (0.05%, mín. 1,000 unidades) entra en `iAsset` a la bóveda.
2. Mientras permanece en la bóveda, **genera más rendimiento PoEL automáticamente**, aumentando el pozo semanal de los usuarios.
3. El contrato incorpora `withdraw_protocol_fees`:
   - Permite al Admin/DAO retirar el excedente de `iAsset` generado por comisiones (que supera los depósitos de los usuarios) directamente hacia la tesorería de Hoglet DAO o el Burner de Souls.
4. `set_flash_loans` actúa como **Kill-Switch de Emergencia** si se requiere pausar los préstamos flash.

---

## 3. Matriz de Estados y Acciones Permitidas

| Estado del Contrato | Depósitos | Retiros | Flash Loans | Harvest | Draw |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Normal (Entre sorteos)** | ✅ Permitido | ✅ Permitido | ✅ Permitido | ✅ Permitido | ⏳ Requiere T+7d |
| **Awaiting Randomness (Sorteo en curso)** | ✅ (Van a pending) | ⛔ Bloqueado temporalmente | ⛔ Bloqueado | ⛔ Pausado | ⛔ Ya solicitado |
| **Paused (Admin Emergency)** | ⛔ Bloqueado | ⛔ Bloqueado | ⛔ Bloqueado | ⛔ Bloqueado | ⛔ Bloqueado |
