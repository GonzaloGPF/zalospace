---
title: 'Pagos con Stripe en Laravel sin fiarse del navegador'
description: Cómo cobrar con Stripe y Laravel Cashier usando PaymentIntents, confirmar cada pedido preguntando a Stripe (no al navegador), pagar a los vendedores con Stripe Connect y testearlo todo sin llamar a Stripe.
---

# Pagos con Stripe en Laravel sin fiarse del navegador

## Introducción {#intro}

[Talent Battles](https://talentbattles.com) también es una tienda: cualquiera puede vender sus beats o sus diseños, y la plataforma se queda una comisión. Así que cada compra tiene dos partes:

- **Cobrar al comprador**, con tarjeta o con los métodos de pago que Stripe ofrezca en su país.
- **Pagar a cada vendedor** su parte, en su propia cuenta de Stripe.

Este es el recorrido completo de una compra:

```mermaid
sequenceDiagram
    participant N as Navegador
    participant L as Laravel
    participant S as Stripe
    N->>L: Pide un PaymentIntent (importe y email)
    L->>S: Crea el PaymentIntent
    L-->>N: client_secret
    Note over N: Payment Element con la tarjeta
    N->>L: Crea el pedido con el payment_intent_id
    L-->>N: Pedido pendiente y URL de vuelta firmada
    N->>S: confirmPayment (y 3D Secure si hace falta)
    S-->>N: Redirige a la URL de vuelta
    N->>L: Página de éxito
    L->>S: ¿Está cobrado?
    S->>L: Webhook payment_intent.succeeded
    L->>S: ¿Está cobrado?
    Note over L: El primero que llega completa el pedido
    L->>S: Transferencia a cada vendedor
```

En este tutorial explico cada paso, con el código de Laravel y de Vue, y cómo se testea sin hacer ni una petición real a Stripe.

### El porqué de este tutorial

El error más habitual con Stripe es dar el pedido por pagado cuando el navegador llega a la página de éxito. Esa página tiene una URL, y una URL se puede visitar sin pagar.

**Solo Stripe sabe si un pago se ha cobrado**, y por cuánto. Todo el diseño parte de ahí: el navegador inicia el pago, pero el pedido solo se completa cuando Laravel se lo pregunta a Stripe y la respuesta cuadra con el pedido.

Y cuando hay vendedores, falta lo segundo: llevar a cada uno su dinero, sin pagarle dos veces y sin perder ningún pago si algo falla.

## Requisitos {#requirements}

- [Laravel](https://laravel.com/) con [Laravel Cashier](https://laravel.com/docs/billing) para Stripe. Uso Laravel 13, PHP 8.4 y Cashier 16.
- [Stripe.js](https://github.com/stripe/stripe-js) en el frontend (`@stripe/stripe-js`).
- Una cuenta de Stripe con [Connect](https://docs.stripe.com/connect) activado, para pagar a los vendedores.

```bash
composer require laravel/cashier
yarn add @stripe/stripe-js
```

Las claves van en el `.env`:

```bash title=".env"
STRIPE_KEY=pk_test_...
STRIPE_SECRET=sk_test_...
STRIPE_WEBHOOK_SECRET=whsec_...
```

> [!WARNING]
> Cashier solo comprueba la firma de los webhooks si `STRIPE_WEBHOOK_SECRET` tiene valor. Sin él, cualquiera puede enviar a `/stripe/webhook` un evento inventado. Configúralo siempre en producción: es el secreto del endpoint que creas en el panel de Stripe.

Toda la comunicación con Stripe está en una clase, `StripeApi`. Usa el SDK de Stripe (que viene con Cashier) y los métodos de Cashier para los clientes y sus tarjetas. Si Stripe falla, cada método registra el error y devuelve `null`, y quien lo llama decide qué hacer.

## Crear el PaymentIntent {#payment-intent}

Un **PaymentIntent** es la intención de cobrar un importe. Se crea en el servidor, con la clave secreta, y el navegador lo completa después con los datos de la tarjeta. Así los datos de pago nunca pasan por tu servidor.

```php title="app/Api/StripeApi.php"
/**
 * Valid for logged and not logged users
 *
 * @param  array{payment_method?: string|null, confirmation_method?: string, automatic_payment_methods?: null, payment_method_types?: array<int, string>, confirm?: bool}  $options
 */
public function createPaymentIntent(float $amount, string $email, ?User $user = null, array $options = []): ?Payment
{
    if (! $this->isEnabled()) {
        return null;
    }

    $user = $user ?? $this->user;

    $customer = $this->createOrGetStripeCustomer($user);

    try {
        $paymentIntent = PaymentIntent::create(array_filter([
            'amount' => $this->getStripeAmount($amount),
            'setup_future_usage' => empty($customer) ? null : 'on_session', // 'off_session',
            'currency' => $user->currency ?? $this->currency,
            'customer' => $customer?->id,
            //                'payment_method_types' => ['card'],
            'automatic_payment_methods' => [
                'enabled' => true,
            ],
            //                'application_fee_amount' => config('company.fees.creation'), // Can only apply an application_fee_amount (using an OAuth key or Stripe-Account header) or destination payment (using `transfer_data[destination]`)
            'receipt_email' => $email,
            ...$options,
        ], fn ($value) => $value !== null));

        return new Payment($paymentIntent);
    } catch (Exception $exception) {
        Logger::exception($exception);

        return null;
    }
}
```

- **`automatic_payment_methods`**: Stripe enseña los métodos de pago que tengas activados en el panel y que valgan para ese cliente, no solo la tarjeta.
- **`setup_future_usage`**: si el comprador tiene cuenta, la tarjeta se guarda en su cliente de Stripe para la próxima compra. Un invitado no tiene cliente, y `array_filter()` quita las dos claves.
- **`receipt_email`**: Stripe manda el recibo a ese email.

Los importes van **en céntimos**, como enteros:

```php title="app/Api/StripeApi.php"
private function getStripeAmount(float $amount): int
{
    return (int) round($amount * 100); // 19.99 * 100 is 1998.9999999999998 in floating point
}
```

> [!WARNING]
> Sin `round()`, `(int) (19.99 * 100)` da 1998, porque en coma flotante `19.99 * 100` es `1998.9999999999998` y la conversión a entero corta los decimales. Le cobrarías un céntimo menos a cada pedido de 19,99, y la comprobación del importe (más abajo) lo daría por no pagado.

El controlador devuelve el `client_secret` del PaymentIntent, que es lo que necesita Stripe.js:

```php title="app/Http/Controllers/Stripe/PaymentIntentController.php"
public function store(): JsonResponse
{
    request()->validate([
        'amount' => 'required|numeric|min:0',
        'email' => 'required|email',
    ]);

    $payment = $this->stripeApi->createPaymentIntent(request('amount'), request('email'));

    if (! $payment) {
        return $this->emptyResponse();
    }

    return $this->dataResponse($this->buildMessage('created'), [
        'client_secret' => $payment->clientSecret(),
        //            'payment_intent_id'=> $payment->id, // Not allowed, client must fetch paymentId with stripe.js using client_secret
    ]);
}
```

En el navegador, ese `client_secret` monta el **Payment Element**, el formulario de pago de Stripe:

```js title="resources/js/objects/Stripe.js"
stripeElements = stripe.elements({
    clientSecret,
    loader: 'auto',
    appearance: {
        theme: 'night',
        labels: 'floating'
    }});
```

> [!NOTE]
> El importe del PaymentIntent lo manda el navegador, el total del carrito. No pasa nada si alguien lo cambia: el pedido se calcula en el servidor, y solo se completa si Stripe ha cobrado al menos ese total. Lo verás en [Solo Stripe decide](#confirm).

## Crear el pedido y confirmar el pago {#order}

Al pulsar "Pagar", el navegador hace tres cosas, en este orden:

```js title="resources/js/composables/usePaymentIntents.js"
async function confirmPayment() {
    errors.value = null;

    const email = lastEmail.value;

    if (! email) {
        return;
    }

    const paymentIntentId = await getPayment();

    if (! paymentIntentId) {
        return;
    }

    const order = await postJson('orders', {
        email,
        payment_intent_id: paymentIntentId,
        ...consents.value,
    });

    if (! order?.return_url) {
        return;
    }

    isWorking.value = true;

    const errorMsg = await Stripe.confirmPayment(email, order.return_url);

    errors.value = {
        stripe_error: [errorMsg]
    };

    isWorking.value = false;
}
```

1. Saca el id del PaymentIntent a partir del `client_secret`, con `stripe.retrievePaymentIntent()`.
2. Crea el pedido con ese id. El pedido nace **pendiente**.
3. Confirma el pago con Stripe.js.

El pedido se crea antes de pagar para que exista algo que completar cuando vuelva la confirmación, venga del navegador o del webhook. Laravel calcula el total a partir del carrito, guarda el id del PaymentIntent y devuelve la URL a la que Stripe tiene que volver:

```php title="app/Http/Controllers/OrderController.php"
public function store(OrderRequest $request): JsonResponse
{
    /** @var ?User $user */
    $user = auth()->user();

    $email = $user->email ?? $request->get('email');

    $order = $this->orderService->createFromCart($this->cartService->getOrCreateCart(), $email, [
        'payment_intent_id' => $request->get('payment_intent_id'),
        ...$request->consents(),
    ]);

    if (! $order) {
        return $this->emptyResponse();
    }

    return $this->storeResponse((new OrderResource($order))
        ->additional([
            'return_url' => URL::signedRoute('orders.success', compact('order')),
        ]));
}
```

Es una **URL firmada**: lleva una firma que Laravel comprueba con el middleware `signed`, así que no se puede cambiar el id del pedido para completar otro.

```php title="routes/web.php"
Route::get('orders/{order}/success', OrderSuccessController::class)
    ->name('orders.success')
    ->middleware('signed');
```

Por último, `confirmPayment()` de Stripe.js cobra. Si la tarjeta pide 3D Secure, Stripe enseña su ventana. Si todo va bien, el navegador se va a la URL de vuelta, y si no, la función devuelve el error:

```js title="resources/js/objects/Stripe.js"
const { error } = await stripeInstance.confirmPayment({
    elements: stripeElements,
    confirmParams: {
        return_url: returnUrl, // after payment completion page
        receipt_email: email,
    },
});
```

## Solo Stripe decide si está pagado {#confirm}

La página de éxito no da nada por hecho. Si el pedido aún no está completado, se lo pregunta a `PaymentService`:

```php title="app/Http/Controllers/Stripe/OrderSuccessController.php"
/**
 * @throws AuthorizationException
 */
public function __invoke(int $orderId): View
{
    /** @var Order $order */
    $order = Order::withoutGlobalScopes()->findOrFail($orderId);

    if ($order->payment_state !== PaymentStates::SUCCESS) {
        $this->authorize('update', $order); // TODO: test it

        if ($this->paymentService->confirmOrder($order)) {
            SessionMessage::flashMessage(tAction('confirmed', null, false));
        }
    }

    return view('app')->with(['user' => $this->userService->getUserData()]);
}
```

Y `confirmOrder()` es el **único sitio** que puede completar un pedido:

```php title="app/Services/PaymentService.php"
/**
 * Completes an order if Stripe confirms its payment. This is the only place that can do it: the success page,
 * the webhook and paying with a saved card can happen at once, and the lock stops them from completing it twice.
 */
public function confirmOrder(Order $order): bool
{
    $paymentIntentId = $order->meta['payment_intent_id'] ?? null;

    if (! $paymentIntentId) {
        return false;
    }

    return (bool) Cache::lock("payment_intent.$paymentIntentId", 60)->get(function () use ($order, $paymentIntentId) {
        if ($order->refresh()->payment_state === PaymentStates::SUCCESS) {
            return true;
        }

        if ($this->isPaymentIntentUsed($order, $paymentIntentId) || ! resolve(StripeApi::class)->isOrderPaid($order)) {
            return false;
        }

        OrderSuccess::dispatch($order->unsetRelations());

        return true;
    });
}

/**
 * Nothing stops an order from being created with the payment intent of another one, which would get it for free.
 */
private function isPaymentIntentUsed(Order $order, string $paymentIntentId): bool
{
    return Order::withoutGlobalScopes()
        ->where('meta->payment_intent_id', $paymentIntentId)
        ->where('payment_state', PaymentStates::SUCCESS)
        ->whereKeyNot($order->id)
        ->exists();
}
```

Tres protecciones:

- **Un lock por PaymentIntent.** La página de éxito, el webhook y el pago con tarjeta guardada pueden llegar a la vez. `Cache::lock()->get()` no espera: si otro proceso tiene el lock, devuelve `false` sin hacer nada, y el pedido lo completa el que lo tiene. Así nunca se completa dos veces. Los locks necesitan un driver de caché que los admita, como el de ficheros, la base de datos o Redis.
- **Un pago, un pedido.** Nada impide crear un pedido nuevo con el `payment_intent_id` de otro que ya se pagó. Sin esta comprobación, el segundo pedido saldría gratis.
- **Preguntar a Stripe.** `isOrderPaid()`:

```php title="app/Api/StripeApi.php"
/**
 * The browser can reach the success page without paying, so only Stripe can tell if an order was paid:
 * the payment has to be charged, in the right currency, for at least the total of the order.
 */
public function isOrderPaid(Order $order): bool
{
    $paymentIntentId = $order->meta['payment_intent_id'] ?? null;

    if (! $this->isEnabled() || ! $paymentIntentId) {
        return false;
    }

    $paymentIntent = $this->retrievePaymentIntent($paymentIntentId);

    if ($paymentIntent?->status !== self::OK_PAYMENT_STATUS) {
        return false;
    }

    /** @var ?User $buyer */
    $buyer = $order->createdBy;

    $isFullyPaid = $paymentIntent->currency === strtolower($buyer->currency ?? $this->currency)
        && $paymentIntent->amount_received >= $this->getStripeAmount($order->total);

    if (! $isFullyPaid) {
        Logger::error('Stripe payment does not cover the order', [
            'order' => $order->id,
            'total' => $order->total,
            'payment_intent' => $paymentIntentId,
            'amount_received' => $paymentIntent->amount_received,
            'currency' => $paymentIntent->currency,
        ]);
    }

    return $isFullyPaid;
}
```

El pago tiene que estar cobrado (`succeeded`), en la moneda del pedido y por al menos su total. `amount_received` es lo que Stripe ha cobrado de verdad, no lo que se pidió.

Si todo cuadra, se lanza el evento `OrderSuccess`, y sus listeners hacen el resto: marcan el pedido como pagado, dan acceso a lo comprado, mandan el email y crean las ventas de cada vendedor.

```php title="app/Providers/EventServiceProvider.php"
OrderSuccess::class => [
    SetPaymentAsSuccess::class,
    ProcessCreationLines::class,
    ProcessPromoLines::class,
    ProcessPointLines::class,
    ProcessDonationLines::class,
    CreateActivity::class,
    CreateNotification::class,
    SendOrderSuccessEmail::class,
    CreateSales::class,
],
```

## El webhook {#webhook}

El navegador puede no volver nunca: el comprador cierra la pestaña justo después de pagar, se queda sin batería, o el método de pago tarda días en confirmarse. Para eso está el webhook: Stripe avisa al servidor de cada cambio en el pago.

Cashier ya registra la ruta `POST /stripe/webhook`, comprueba la firma (si has configurado el secreto) y lanza el evento `WebhookReceived` con cada aviso. Solo hay que escucharlo:

```php title="app/Listeners/HandleStripeWebhook.php"
/**
 * Handle the event.
 */
public function handle(WebhookReceived $event): void
{
    $stripeEvent = $event->payload['type'] ?? null;

    if (! $stripeEvent) {
        return;
    }

    DB::table('webhook_calls')->insert([
        'name' => "StripeWebhook:$stripeEvent",
        'payload' => json_encode($event->payload),
        'exception' => null,
        'created_at' => now(),
        'updated_at' => now(),
    ]);

    if ($stripeEvent === 'account.updated') { // TODO: check about customer.updated
        HandleAccountUpdated::dispatch($event->payload);
    }

    if (in_array($stripeEvent, ['payment_intent.succeeded', 'payment_intent.payment_failed', 'payment_intent.processing', 'payment_intent.requires_action'])) {
        HandlePaymentIntent::dispatch($event->payload, $stripeEvent);
    }
}
```

Cada aviso se guarda en una tabla, `webhook_calls`, que viene muy bien para saber qué ha mandado Stripe cuando algo no cuadra. Los de pago van a un job:

```php title="app/Jobs/HandlePaymentIntent.php"
/**
 * The webhook only reports that a payment has changed. Its order is completed or marked as failed only if Stripe
 * agrees, so a forged webhook cannot do either.
 */
public function handle(PaymentService $paymentService): void
{
    try {
        $paymentIntentId = data_get($this->payload, 'data.object.id');

        // Webhooks have no user or session, so the scopes of Order would hide every order
        $order = Order::withoutGlobalScopes()
            ->where('meta->payment_intent_id', $paymentIntentId)
            ->latest('id')
            ->first();

        if (! $order) {
            return;
        }

        if ($this->paymentIntentEvent === 'payment_intent.succeeded') {
            $paymentService->confirmOrder($order);
        }

        if ($this->paymentIntentEvent === 'payment_intent.payment_failed') {
            $paymentService->failOrder($order);
        }
    } catch (Exception $exception) {
        Logger::exception($exception);
    }
}
```

- Busca el pedido sin los scopes globales. `Order` tiene uno que solo deja ver los pedidos propios, y un webhook no tiene usuario ni sesión.
- Si hay varios pedidos con el mismo PaymentIntent (el comprador pulsó "Pagar" dos veces), completa el último.
- **No decide nada por su cuenta.** Con `payment_intent.succeeded` llama a `confirmOrder()`, y con `payment_intent.payment_failed`, a `failOrder()`. Los dos preguntan a Stripe: el webhook es un aviso de que hay que mirar, no una prueba.

`failOrder()` usa el mismo lock que `confirmOrder()`, y solo marca el pedido como fallido si Stripe lo tiene así:

```php title="app/Services/PaymentService.php"
/**
 * Marks an order as failed if Stripe has its payment as failed: the webhook that reports it could be forged. An order
 * completed in the meantime, by a retried payment for example, is never undone, and the lock is the one of confirmOrder.
 */
public function failOrder(Order $order): bool
{
    $paymentIntentId = $order->meta['payment_intent_id'] ?? null;

    if (! $paymentIntentId) {
        return false;
    }

    return (bool) Cache::lock("payment_intent.$paymentIntentId", 60)->get(function () use ($order, $paymentIntentId) {
        if ($order->refresh()->payment_state === PaymentStates::SUCCESS || ! resolve(StripeApi::class)->hasPaymentFailed($paymentIntentId)) {
            return false;
        }

        $order->forceFill(['payment_state' => PaymentStates::ERROR])->save();

        return true;
    });
}
```

```php title="app/Api/StripeApi.php"
/**
 * After a failed attempt, Stripe keeps the error and waits for another payment method. A payment that has not been
 * tried yet waits too, but without an error.
 */
public function hasPaymentFailed(string $paymentIntentId): bool
{
    if (! $this->isEnabled()) {
        return false;
    }

    $paymentIntent = $this->retrievePaymentIntent($paymentIntentId);

    return $paymentIntent?->status === self::FAILED_PAYMENT_STATUS && isset($paymentIntent->last_payment_error);
}
```

Cuando un intento falla, Stripe guarda el error en `last_payment_error` y el pago vuelve a esperar un método de pago (`requires_payment_method`). Un pago que aún no se ha intentado también espera, pero sin error, así que hacen falta las dos condiciones. Y un pedido ya completado, por ejemplo por un segundo intento que sí salió bien, nunca se deshace.

> [!NOTE]
> ¿Por qué preguntar a Stripe, si la firma ya garantiza que el aviso viene de Stripe? Por dos motivos. Stripe no garantiza que los avisos lleguen en orden, y un fallo antiguo podría llegar después del reintento que salió bien. Y si algún día falta el secreto en un servidor, un aviso inventado no puede hacer nada.

> [!TIP]
> Para probar los webhooks en local, la [CLI de Stripe](https://docs.stripe.com/stripe-cli) los reenvía a tu máquina: `stripe listen --forward-to localhost/stripe/webhook`. Te da un `whsec_...` para el `.env`.

## Pagar con una tarjeta guardada {#saved-card}

Un comprador con cuenta y tarjeta guardada puede pagar con un clic, sin Payment Element. El PaymentIntent se crea ya confirmado, con su tarjeta por defecto:

```php title="app/Api/StripeApi.php"
/**
 * Valid only for logged users
 */
public function createConfirmedPaymentIntent(float $amount): ?Payment
{
    if (! $this->isEnabled()) {
        return null;
    }

    $paymentMethod = $this->getDefaultPaymentMethod();

    try {
        return $this->createPaymentIntent($amount, $this->user->email, $this->user, [
            'payment_method' => $paymentMethod?->asStripePaymentMethod()->id,
            'confirmation_method' => 'automatic',
            'automatic_payment_methods' => null, // Stripe would require a return_url otherwise
            'payment_method_types' => ['card'],
            'confirm' => true,
        ]);
    } catch (Exception $exception) {
        Logger::exception($exception);

        return null;
    }
}
```

Aquí `automatic_payment_methods` se anula y se pide solo `card`. Algunos métodos automáticos redirigen a la web del banco, y Stripe exigiría una URL de vuelta que en un pago de un clic no hay.

El controlador crea el pedido con ese PaymentIntent y lo confirma por el mismo camino de siempre:

```php title="app/Http/Controllers/PayNowController.php"
public function store(PayNowRequest $request): JsonResponse
{
    $cart = $this->user->cart;

    $payment = $this->stripeApi->createConfirmedPaymentIntent($cart->getTotal());

    if (! $payment) {
        return $this->emptyResponse();
    }

    try {
        $payment->validate();
    } catch (Exception $exception) {
        return $this->emptyResponse($exception->getMessage());
    }

    $order = $this->orderService->createFromCart($cart, $this->user->email, [
        'payment_intent_id' => $this->stripeApi->getPaymentIntentId($payment),
        ...$request->consents(),
    ]);

    if (! $order) {
        return $this->emptyResponse();
    }

    if (! $this->paymentService->confirmOrder($order)) {
        return $this->emptyResponse();
    }

    return $this->storeResponse((new OrderResource($order))
        ->additional([
            'secret' => $payment->clientSecret(),
        ]));
}
```

`$payment->validate()` es de Cashier: lanza una excepción si el pago necesita una acción del comprador, como 3D Secure. En ese caso, el pedido no llega a crearse.

## Pagar a los vendedores con Stripe Connect {#connect}

Cada vendedor tiene una **cuenta conectada** de Stripe, de tipo *Express*: Stripe se encarga de pedirle sus datos, verificar su identidad y pagarle en su banco. La plataforma solo crea la cuenta y le manda a completarla:

```php title="app/Api/StripeApi.php"
/**
 * @throws ValidationException
 */
public function createAccount(User $user): ?Account
{
    if (! $this->isEnabled()) {
        return null;
    }

    try {
        return Account::create([
            'country' => Str::upper($user->address['country_code'] ?? null),
            'type' => 'express',
            'email' => $user->email,
            'capabilities' => [
                'card_payments' => ['requested' => true],
                'transfers' => ['requested' => true],
            ],
            'business_type' => 'individual',
            'business_profile' => ['url' => route('users.show', $user->id)],
            'individual' => [
                'email' => $user->email,
                'first_name' => $user->name,
                'last_name' => $user->last_name,
                'phone' => $user->phone,
                'gender' => strtolower($user->gender?->value),
                'dob' => [
                    'day' => $user->birthdate?->day,
                    'month' => $user->birthdate?->month,
                    'year' => $user->birthdate?->year,
                ],
                'address' => $user->toStripeAddress(),
            ],
        ]);
    } catch (InvalidRequestException $exception) {
        throw ValidationException::withMessages([
            'stripe_errors' => [$exception->getMessage()],
        ]);
    } catch (ApiErrorException $exception) {
        Logger::exception($exception);

        return null;
    }
}

public function createAccountLink(?User $user = null): ?string
{
    if (! $this->isEnabled()) {
        return null;
    }

    $user = $user ?? $this->user;

    try {
        return AccountLink::create([
            'account' => $user->account['id'] ?? null,
            'refresh_url' => URL::to(self::REFRESH_PATH),
            'return_url' => URL::to(self::RETURN_PATH),
            'type' => 'account_onboarding',
        ])->url;
    } catch (Exception $exception) {
        Logger::exception($exception);

        return null;
    }
}
```

`createAccountLink()` devuelve una URL de Stripe con el formulario del vendedor. Al terminar, vuelve a su perfil. Cuando Stripe revisa sus datos, avisa con el webhook `account.updated`. El aviso solo sirve para saber qué cuenta ha cambiado: el job pide la cuenta a Stripe y guarda esa.

```php title="app/Jobs/Stripe/HandleAccountUpdated.php"
/**
 * The webhook only reports which account has changed, and it could be forged. The account saved is the one Stripe
 * returns, since it decides if the user can sell, and the user keeps theirs if Stripe cannot be reached.
 */
public function handle(StripeApi $stripeApi): void
{
    try {
        $accountId = data_get($this->payload, 'data.object.id');

        if (! is_string($accountId) || $accountId === '') {
            return;
        }

        $user = User::firstWhere('account->id', $accountId);

        if (! $user) {
            return;
        }

        $account = $stripeApi->getAccount($user);

        if (! $account) {
            return;
        }

        $user
            ->forceFill(['account' => $account->toArray()])
            ->save();
    } catch (Exception $e) {
        Logger::exception($e);
    }
}
```

Importa porque de esa cuenta depende `isAccountReady()`, que decide si el usuario puede poner productos a la venta. Si Stripe no responde, el usuario se queda con la que tenía.

### Las ventas

Al completarse un pedido, el listener `CreateSales` crea una venta por cada creación vendida, con la comisión ya descontada:

```php title="app/Services/SaleService.php"
$commissionAmount = $orderLine->total_with_taxes * ($this->creationCommission / 100);
```

Y el evento `SalesCreated` llama a `payToSeller()` para cada una:

```php title="app/Services/PaymentService.php"
/**
 * Transfers the seller's part of a sale to their Stripe account, from the charge that paid the order. A sale
 * keeps its transfer, so it is never paid twice; one that could not be paid stays pending for app:pay-sellers.
 */
public function payToSeller(Sale $sale): bool
{
    if ($sale->transfer_id) {
        return true;
    }

    $accountId = $sale->createdBy?->account['id'] ?? null;
    $paymentIntentId = Order::withoutGlobalScopes()->find($sale->orderLine?->order_id)?->meta['payment_intent_id'] ?? null;

    if (! $accountId || ! $paymentIntentId) {
        Logger::error('A sale cannot be paid to its seller', [
            'sale' => $sale->id,
            'account' => $accountId,
            'payment_intent' => $paymentIntentId,
        ]);

        return false;
    }

    $stripeApi = resolve(StripeApi::class);
    $chargeId = $stripeApi->getChargeId($paymentIntentId);
    $transfer = $chargeId ? $stripeApi->transferToSeller($sale, $accountId, $chargeId) : null;

    if (! $transfer) {
        return false;
    }

    $sale->forceFill(['transfer_id' => $transfer->id])->save();

    return true;
}
```

### La transferencia

Stripe llama a este modelo [cargos y transferencias separados](https://docs.stripe.com/connect/separate-charges-and-transfers): la plataforma cobra el pedido entero y después transfiere a cada vendedor su parte. Encaja con un carrito que puede tener creaciones de varios vendedores.

```php title="app/Api/StripeApi.php"
/**
 * The charge that paid a payment intent, which funds the transfers to the sellers.
 */
public function getChargeId(string $paymentIntentId): ?string
{
    $charge = $this->retrievePaymentIntent($paymentIntentId)?->latest_charge;

    return is_string($charge) ? $charge : $charge?->id;
}

/**
 * Sends the seller's part of a sale to their connected account. Tied to the charge that paid the order, the
 * transfer can be made before that money is available, and the idempotency key stops it from being sent twice.
 */
public function transferToSeller(Sale $sale, string $accountId, string $chargeId): ?Transfer
{
    if (! $this->isEnabled()) {
        return null;
    }

    try {
        return Transfer::create([
            'amount' => $this->getStripeAmount($sale->total),
            'currency' => $this->currency,
            'destination' => $accountId,
            'source_transaction' => $chargeId,
            'description' => $sale->description,
            'metadata' => ['sale_id' => (string) $sale->id],
        ], ['idempotency_key' => "sale_{$sale->id}_transfer"]);
    } catch (Exception $exception) {
        Logger::exception($exception, ['sale' => $sale->id]);

        return null;
    }
}
```

- **`source_transaction`** ata la transferencia al cargo que pagó el pedido. Sin ella, Stripe la sacaría del saldo disponible de la plataforma, y el dinero de una tarjeta tarda unos días en estar disponible: la transferencia fallaría por falta de saldo. Con ella, se hace al momento y el dinero llega al vendedor cuando llega a la plataforma.
- **`idempotency_key`**: si la misma transferencia se pide dos veces con la misma clave, Stripe devuelve la primera en lugar de crear otra. Guarda las claves al menos 24 horas, así que un reintento cercano (un timeout, un job repetido) nunca paga dos veces. Para siempre, la protección es el `transfer_id` de la venta, que verás a continuación.
- **`metadata`**: el id de la venta queda en Stripe, así que desde su panel sabes a qué venta corresponde cada transferencia.

La venta guarda el id de la transferencia (`transfer_id`). Si el vendedor aún no tenía la cuenta lista, o Stripe falló, la venta se queda sin él, pendiente. Un comando las vuelve a intentar:

```php title="app/Console/Commands/Live/PaySellers.php"
/**
 * Sales from before transfers have no order line, so they are left out.
 */
public function handle(PaymentService $paymentService): int
{
    $sales = Sale::withoutGlobalScopes()
        ->whereNull('transfer_id')
        ->whereNotNull('order_line_id')
        ->with('createdBy')
        ->get();

    $paid = $sales->filter(fn (Sale $sale) => $paymentService->payToSeller($sale))->count();

    $this->info("Paid $paid of {$sales->count()} pending sales.");

    return $paid === $sales->count() ? self::SUCCESS : self::FAILURE;
}
```

```bash
php artisan app:pay-sellers
```

## Tests {#tests}

Testear pagos tiene un problema: no quieres que cada test llame a Stripe, ni siquiera en modo test. Es lento, necesita red y claves, y no puedes provocar a voluntad un pago a medias o en otra moneda.

Hay dos niveles:

- Los tests de los controladores sustituyen `StripeApi` entero por un mock de Mockery (`$this->mock(StripeApi::class, ...)`). Prueban lo que hace cada endpoint según lo que conteste Stripe.
- Los tests de `StripeApi` y del flujo de pago **solo falsean la capa HTTP del SDK de Stripe**. Todo lo demás es real: Cashier, el SDK, `StripeApi`, `PaymentService` y la base de datos.

El SDK de Stripe no usa el cliente HTTP de Laravel, así que `Http::fake()` no sirve. Pero permite cambiar su cliente HTTP con `ApiRequestor::setHttpClient()`, y basta con una clase que implemente su interfaz:

```php title="tests/Feature/Stripe/OrderPaymentTest.php"
protected function setUp(): void
{
    parent::setUp();

    config(['services.stripe.secret' => 'sk_test_key', 'cashier.secret' => 'sk_test_key']);

    $this->stripe = new class implements ClientInterface
    {
        public ?array $paymentIntent = null;

        public function request($method, $absUrl, $headers, $params, $hasFile, $apiMode = 'v1', $maxNetworkRetries = null)
        {
            return $this->paymentIntent
                ? [json_encode($this->paymentIntent), 200, []]
                : [json_encode(['error' => ['message' => 'No such payment_intent']]), 404, []];
        }
    };

    ApiRequestor::setHttpClient($this->stripe);
}

protected function tearDown(): void
{
    ApiRequestor::setHttpClient(null);

    parent::tearDown();
}
```

`request()` devuelve el cuerpo, el código HTTP y las cabeceras, como haría Stripe. Con eso, cada test elige qué sabe Stripe del pago. El más importante comprueba que **visitar la página de éxito sin haber pagado no completa nada**, para cada forma de no haber pagado:

```php title="tests/Feature/Stripe/OrderPaymentTest.php"
#[Test]
#[DataProvider('unpaidPayments')]
public function an_order_is_not_completed_by_visiting_the_success_page_without_paying(array $payment)
{
    Event::fake([OrderSuccess::class]);
    $this->stripeHasPayment($payment);

    $this->visitSuccessPage($this->order())->assertSuccessful();

    Event::assertNotDispatched(OrderSuccess::class);
}

public static function unpaidPayments(): array
{
    return [
        'waiting for a card' => [['status' => 'requires_payment_method', 'amount_received' => 0]],
        'waiting for 3D Secure' => [['status' => 'requires_action', 'amount_received' => 0]],
        'still processing' => [['status' => 'processing', 'amount_received' => 0]],
        'canceled' => [['status' => 'canceled', 'amount_received' => 0]],
        'paying less than the order' => [['amount_received' => 1998]],
        'paying a tiny part of the order' => [['amount_received' => 50]],
        'paying in another currency' => [['currency' => 'jpy']],
    ];
}
```

Los ayudantes del test crean un pedido de 19,99 € y preparan la respuesta de Stripe, que por defecto es un pago correcto de 1999 céntimos:

```php title="tests/Feature/Stripe/OrderPaymentTest.php"
private function stripeHasPayment(array $payment = []): void
{
    $this->stripe->paymentIntent = array_merge([
        'id' => 'pi_1',
        'object' => 'payment_intent',
        'status' => 'succeeded',
        'amount' => 1999,
        'amount_received' => 1999,
        'currency' => 'eur',
    ], $payment);
}

private function visitSuccessPage(Order $order): TestResponse
{
    return $this->get(URL::signedRoute('orders.success', ['order' => $order->id]));
}
```

El cliente falso también sirve para comprobar **qué se envía** a Stripe. En otro test guarda cada petición, y así se puede mirar la transferencia a un vendedor campo a campo, incluida la cabecera de idempotencia:

```php title="tests/Feature/Stripe/StripeApiRequestsTest.php"
#[Test]
public function the_seller_part_of_a_sale_goes_to_their_account_from_the_charge_of_the_order()
{
    /** @var Sale $sale */
    $sale = create(Sale::class, ['amount' => 20, 'commission_amount' => 2, 'total' => 18]);

    $transfer = resolve(StripeApi::class)->transferToSeller($sale, 'acct_1', 'ch_1');

    $this->assertSame('tr_1', $transfer->id);

    $request = collect($this->http->requests)->firstWhere('absUrl', 'https://api.stripe.com/v1/transfers');

    $this->assertSame(1800, $request['params']['amount']);
    $this->assertSame('eur', $request['params']['currency']);
    $this->assertSame('acct_1', $request['params']['destination']);
    $this->assertSame('ch_1', $request['params']['source_transaction']);
    $this->assertSame(['sale_id' => (string) $sale->id], $request['params']['metadata']);
    $this->assertContains("Idempotency-Key: sale_{$sale->id}_transfer", $request['headers']);
}
```

Los avisos de fallo se prueban igual. Si Stripe tiene el pago con `last_payment_error`, el pedido pasa a fallido. Si está pagado, sin intentar, procesando o Stripe no lo conoce, sigue pendiente. Y las cuentas, con un cliente falso que devuelve una cuenta: el aviso puede decir que está lista, pero se guarda lo que diga Stripe.

> [!TIP]
> El SDK guarda el cliente HTTP en una propiedad estática, así que hay que devolverlo a `null` en el `tearDown()`. Si no, el cliente falso seguiría activo en los tests siguientes.

## Mejoras posibles {#improvements}

- **Calcular el importe del PaymentIntent en el servidor.** Hoy lo manda el navegador y el servidor lo comprueba al final. Calcularlo a partir del carrito evitaría pagos que luego no completan el pedido, por ejemplo si el carrito cambia en otra pestaña.
- **Devoluciones.** Si un pago se devuelve desde el panel de Stripe, la transferencia al vendedor no se deshace sola. Escuchar `charge.refunded` y revertir la transferencia (`Transfer::createReversal()`) cerraría el círculo.

## Código {#code}

Todo el código está en los apartados anteriores:

| Fichero | Apartado |
| :- | :- |
| `app/Api/StripeApi.php` | [PaymentIntent](#payment-intent), [Solo Stripe decide](#confirm), [El webhook](#webhook), [Tarjeta guardada](#saved-card) y [Connect](#connect) |
| `app/Services/PaymentService.php` | [Solo Stripe decide](#confirm), [El webhook](#webhook) y [Connect](#connect) |
| `app/Http/Controllers/OrderController.php` | [Crear el pedido](#order) |
| `app/Http/Controllers/Stripe/OrderSuccessController.php` | [Solo Stripe decide](#confirm) |
| `app/Listeners/HandleStripeWebhook.php` | [El webhook](#webhook) |
| `app/Jobs/HandlePaymentIntent.php` | [El webhook](#webhook) |
| `app/Jobs/Stripe/HandleAccountUpdated.php` | [Connect](#connect) |
| `app/Http/Controllers/PayNowController.php` | [Tarjeta guardada](#saved-card) |
| `app/Console/Commands/Live/PaySellers.php` | [Connect](#connect) |

¡Y ya está!

Ahora el navegador solo inicia los pagos, Stripe es quien dice si se han cobrado, y cada vendedor recibe su parte una sola vez, aunque la página de éxito, el webhook y los reintentos lleguen a la vez.
