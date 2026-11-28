---
title: 'Animar un logo SVG con GSAP en Vue'
description: Cómo animar un logo SVG y un título letra a letra con GSAP en Vue, y tres errores típicos que conviene evitar.
---

# Animar un logo SVG con GSAP en Vue

## Introducción {#intro}

La portada de [Talent Battles](https://talentbattles.com) arranca montando el logo pieza a pieza: aparece la T, la estrella entra girando, los trazos laterales llegan desde los lados y las letras del título caen una detrás de otra. Al hacer clic en el logo, la animación se repite.

![El logo de Talent Battles al terminar la animación](https://zalospace.com/images/tutorials/logo_animation.png)

En este tutorial explico cómo está hecho con [GSAP](https://gsap.com/): una timeline para el logo, una directiva de Vue para partir el título en letras, y tres errores que tenía la primera versión y que es muy fácil cometer.

### El porqué de este tutorial

Hacer que algo se mueva con GSAP es fácil. Lo difícil viene después:

- **Repetir la animación.** Si se crea de nuevo en cada clic, un clic a mitad de la animación puede dejar el logo invisible.
- **Partir el texto en letras.** Los lectores de pantalla pueden leer "T a l e n t" en lugar de "Talent".
- **El movimiento.** Hay usuarios que piden a su sistema que las webs se muevan lo menos posible.

## Requisitos {#requirements}

- [Vue 3](https://vuejs.org/).
- [GSAP 3](https://gsap.com/docs/v3/). Uso la versión 3.15.
- Un logo en SVG, con un `id` en cada pieza que quieras mover.

```bash
yarn add gsap
```

## El logo en SVG {#svg}

Para animar las piezas de un SVG, tienen que estar en la página como elementos del DOM. Con `<img src="logo.svg">` el SVG es una imagen cerrada, y desde fuera no se puede tocar nada de dentro. Por eso el logo es un componente de Vue con el SVG escrito dentro:

```html
<svg viewBox="...">
  <g id="the_t">...</g>
  <g id="star">...</g>
  <g id="upper_left">...</g>
  <g id="lower_left">...</g>
  <g id="upper_right">...</g>
  <g id="lower_right">...</g>
</svg>
```

Cada pieza es un grupo (`<g>`) con su `id`: la T, la estrella y los cuatro trazos de los lados. Si tu logo sale de un programa de diseño, ponles nombre a las capas antes de exportarlo: muchos programas convierten el nombre de cada capa en el `id` de su grupo.

## La timeline del logo {#timeline}

Una **timeline** de GSAP encadena animaciones: cada una empieza cuando termina la anterior, salvo que le digas otra cosa con el último parámetro.

```js title="resources/js/components/core/AppLogo.vue"
const animateLogo = () => {
    gsap.set('#welcome, #logo #the_t, #logo #star, #subtitle, #separator', {
        transformOrigin: 'center center',
    });

    return gsap.timeline()
        .from('#welcome', {
            opacity: 0,
            duration: 0.5
        })
        .from('#logo #the_t', {
            opacity: 0,
            scale: 0,
        })
        .from('#logo #star', {
            opacity: 0,
            scale: 0,
            duration: 1.5,
            ease: 'elastic.out(1, 0.4)',
            rotate: 360
        }, '<')
        .from('#logo #upper_right, #logo #lower_right', {
            opacity: 0,
            xPercent: 100,
            ease: 'back'
        }, '-=1.25')
        .from('#logo #upper_left, #logo #lower_left', {
            opacity: 0,
            xPercent: -100,
            ease: 'back'
        }, '-=1')
        .from('#separator', {
            opacity: 0,
            width: 0,
        })
        .from('#subtitle', {
            opacity: 0,
            yPercent: -50,
        });
}
```

- **`from()`** anima *desde* los valores que le das *hasta* los que tiene el elemento. Así el CSS describe el logo terminado, y la animación solo dice de dónde viene cada pieza.
- **`transformOrigin: 'center center'`**: en un SVG, las transformaciones giran y escalan por defecto desde la esquina superior izquierda. Sin esto, la estrella giraría alrededor de una esquina en vez de sobre sí misma.
- **El último parámetro** coloca cada animación en la timeline:
  - `'<'` empieza a la vez que la anterior: la estrella gira mientras aparece la T.
  - `'-=1.25'` empieza 1,25 segundos antes de que termine la anterior, para que los trazos lleguen mientras la estrella aún gira.
- **`ease`** da el carácter: `elastic.out` hace que la estrella se pase y rebote, y `back` que los trazos se pasen un poco y vuelvan.

> [!TIP]
> El [visualizador de eases](https://gsap.com/docs/v3/Eases) de GSAP enseña la curva de cada uno y te deja probarla antes de elegir.

## El título, letra a letra {#letters}

Para animar cada letra por separado, cada una tiene que ser un elemento. Lo hace una directiva de Vue:

```js title="resources/js/directives/textSplit.js"
import { nextTick } from 'vue';

/**
 * Wraps each character of the text in a span, so they can be animated one by one. Screen readers would read the
 * spans as separate letters, so they are hidden from them and the element is labelled with the whole text.
 */
export default {
    beforeMount: (el, binding) => {
        const text = el.textContent;
        const className = binding.value;

        if (! text) return;

        el.originalText = text;
        el.setAttribute('aria-label', text);
        el.textContent = '';

        [...text]
            .map(char => toSpan(char, className))
            .forEach(span => el.appendChild(span));

        nextTick(() => el.dispatchEvent(new Event('split')));
    },
    unmounted: el => {
        el.textContent = el.originalText;
    },
}

function toSpan(char, className) {
    const node = document.createElement('span');

    node.setAttribute('aria-hidden', 'true');

    if (className) {
        className.split(' ')
            .forEach(classString => node.classList.add(classString));
    }

    if (char === ' ') {
        node.classList.add('mx-3');
    }

    const content = document.createTextNode(char);

    node.appendChild(content);

    return node;
}
```

- El valor de la directiva son las clases de cada letra. `d-inline-block` es imprescindible: un `span` normal es `inline`, y los elementos `inline` ignoran las transformaciones.
- `[...text]` parte el texto por caracteres de Unicode, no por unidades de UTF-16 como `split('')`. Así un emoji como 🎵 no se parte en dos mitades ilegibles.
- Al terminar, lanza un evento `split` por si algún componente necesita saber cuándo existen las letras.

```html title="resources/js/components/core/AppLogo.vue"
<h1
  id="title"
  v-text-split="'d-inline-block m-0 md:mx-1'"
  class="title-brand"
  v-text="global.getAppName()"
/>
```

Y la animación las hace caer una detrás de otra con `stagger`, que retrasa 0,1 segundos cada letra respecto a la anterior:

```js title="resources/js/components/core/AppLogo.vue"
/**
 * The letters of the title fall into place one after another.
 */
const animateTitle = () => {
    gsap.set('#title span', {
        transformOrigin: 'center center',
    });

    return gsap.from('#title span', {
        opacity: 0,
        yPercent: -100,
        stagger: .1,
        rotate: -20
    });
}
```

![Las letras del título cayendo](https://zalospace.com/images/tutorials/logo_animation_letters.png)

> [!NOTE]
> GSAP tiene su propio plugin para esto, [SplitText](https://gsap.com/docs/v3/Plugins/SplitText/), que viene en el mismo paquete `gsap`. También parte en palabras y líneas, y se encarga de la accesibilidad. Para partir un título en letras, bastan las pocas líneas de la directiva.

## Tres errores típicos {#mistakes}

### 1. Repetir creando animaciones nuevas

La primera versión hacía esto en cada clic:

```js
const onClick = () => {
    animateTitle();
    animateLogo();
}
```

Funciona si esperas a que termine. Pero `from()` toma como valor final el que tiene el elemento **en el momento de crear la animación**. Si el segundo clic llega cuando la estrella va por la mitad, con escala 0,3, la nueva animación va de 0 a 0,3. Y si llega cuando la estrella aún no ha aparecido, va de 0 a 0. Con dos clics seguidos, el logo se quedaba invisible hasta recargar la página.

La solución es crear las animaciones **una sola vez** y repetirlas con `restart()`, que vuelve a los valores que guardó al crearlas:

```js title="resources/js/components/core/AppLogo.vue"
/**
 * A click replays the animations created on mount. New from() tweens would take the halfway values of the running
 * ones as their end, and a quick second click would leave the logo hidden.
 */
const onClick = () => replay?.();
```

> [!TIP]
> Si de verdad necesitas crear la animación en el momento, usa `fromTo()` con los dos extremos escritos. Así no depende del estado en que esté el elemento.

### 2. Un título que se lee letra a letra

Con una letra por `span`, y cada `span` como `inline-block`, el navegador trataba cada letra como un trozo de texto aparte, y un lector de pantalla podía leer el título letra a letra.

La directiva ya lo resuelve con dos atributos:

- `aria-label` con el texto entero en el elemento, que es lo que se lee.
- `aria-hidden="true"` en cada letra, para que no se lean además sueltas.

Lo comprobé en el árbol de accesibilidad de Chrome: antes, el bloque del logo se llamaba "Bienvenido a T a l e n t B a t t l e s…", y ahora "Bienvenido a Talent Battles…", con un encabezado "Talent Battles".

### 3. Mover la web a quien pidió que no se moviera

Algunas personas activan en su sistema la opción de reducir el movimiento, por ejemplo porque las animaciones les marean. El navegador lo expone en la media query `prefers-reduced-motion`, y `gsap.matchMedia()` crea las animaciones solo cuando se cumple:

```js title="resources/js/components/core/AppLogo.vue"
/**
 * Selectors only look inside this component, and nothing moves for those who ask their system for reduced motion.
 * Leaving the page, or turning reduced motion on, reverts everything to how it was.
 */
onMounted(() => {
    media = gsap.matchMedia();

    media.add('(prefers-reduced-motion: no-preference)', () => {
        const title = animateTitle();
        const logo = animateLogo();

        replay = () => {
            title.restart();
            logo.restart();
        };

        return () => {
            replay = null;
        };
    }, root.value);
});

onUnmounted(() => media?.revert());
```

`gsap.matchMedia()` resuelve tres cosas a la vez:

- **El movimiento reducido.** Si la media query no se cumple, la función no se ejecuta: no hay animaciones y el logo se ve directamente terminado. Si el usuario cambia la opción con la página abierta, GSAP deshace o crea las animaciones en ese momento, y la función que devuelve limpia `replay`.
- **Los selectores.** El tercer parámetro, `root.value`, es el elemento raíz del componente. Los selectores como `'#title span'` solo buscan dentro de él, no en toda la página.
- **La limpieza.** `media.revert()` al desmontar el componente mata las animaciones y devuelve los elementos a su estado original. Sin esto, las animaciones seguirían vivas aunque el componente ya no esté en la página.

## Tests {#tests}

Las animaciones las comprobé a mano en el navegador, con un script en la consola. Hace dos clics seguidos en el logo, espera a que termine todo y lee los estilos calculados de cada pieza:

```js
const click = () => document.querySelector('#logo').dispatchEvent(new MouseEvent('click', { bubbles: true }));

click();
await new Promise(r => setTimeout(r, 350));
click();
await new Promise(r => setTimeout(r, 6000));

({
    star: getComputedStyle(document.querySelector('#logo #star')).transform,
    separator: getComputedStyle(document.querySelector('#separator')).width,
    subtitle: getComputedStyle(document.querySelector('#subtitle')).opacity,
});
```

Con la primera versión, la estrella acababa en `matrix(0, 0, 0, 0, ...)` (escala 0), el separador en `0px` y el subtítulo con opacidad `0`. Con la versión nueva, todo termina en `matrix(1, 0, 0, 1, 0, 0)`, `300px` y `1`, también con cuatro clics seguidos y después de salir de la portada y volver.

## Código {#code}

El componente completo:

```html title="resources/js/components/core/AppLogo.vue"
<template>
  <div
    ref="root"
    class="d-flex flex-column justify-center align-center"
  >
    <h4
      id="welcome"
      class="mini-title-brand mb-5"
      v-text="Translator.t('help.welcome_pre_header')"
    />
    <app-icon
      id="logo"
      icon="$brand_big"
      class="cursor-pointer"
      style="width: 128px; height: 128px"
      @click="onClick"
    />
    <h1
      id="title"
      v-text-split="'d-inline-block m-0 md:mx-1'"
      class="title-brand"
      v-text="global.getAppName()"
    />
    <div
      id="separator"
      style="height: 2px; background: white; margin: auto; width: 300px"
    />
    <h4
      id="subtitle"
      class="subtitle-brand text-grey"
      v-text="Translator.t('help.welcome_subheader')"
    />
  </div>
</template>
<script setup>
import { gsap } from 'gsap';
import global from '@/config/global';
import Translator from '@/objects/Translator';
import { default as vTextSplit } from '@/directives/textSplit';
import { onMounted, onUnmounted, ref } from 'vue';
import AppIcon from '@/components/core/AppIcon.vue';

const root = ref(null);
let media = null;
let replay = null;

/**
 * The letters of the title fall into place one after another.
 */
const animateTitle = () => {
    gsap.set('#title span', {
        transformOrigin: 'center center',
    });

    return gsap.from('#title span', {
        opacity: 0,
        yPercent: -100,
        stagger: .1,
        rotate: -20
    });
}

const animateLogo = () => {
    gsap.set('#welcome, #logo #the_t, #logo #star, #subtitle, #separator', {
        transformOrigin: 'center center',
    });

    return gsap.timeline()
        .from('#welcome', {
            opacity: 0,
            duration: 0.5
        })
        .from('#logo #the_t', {
            opacity: 0,
            scale: 0,
        })
        .from('#logo #star', {
            opacity: 0,
            scale: 0,
            duration: 1.5,
            ease: 'elastic.out(1, 0.4)',
            rotate: 360
        }, '<')
        .from('#logo #upper_right, #logo #lower_right', {
            opacity: 0,
            xPercent: 100,
            ease: 'back'
        }, '-=1.25')
        .from('#logo #upper_left, #logo #lower_left', {
            opacity: 0,
            xPercent: -100,
            ease: 'back'
        }, '-=1')
        .from('#separator', {
            opacity: 0,
            width: 0,
        })
        .from('#subtitle', {
            opacity: 0,
            yPercent: -50,
        });
}

/**
 * A click replays the animations created on mount. New from() tweens would take the halfway values of the running
 * ones as their end, and a quick second click would leave the logo hidden.
 */
const onClick = () => replay?.();

/**
 * Selectors only look inside this component, and nothing moves for those who ask their system for reduced motion.
 * Leaving the page, or turning reduced motion on, reverts everything to how it was.
 */
onMounted(() => {
    media = gsap.matchMedia();

    media.add('(prefers-reduced-motion: no-preference)', () => {
        const title = animateTitle();
        const logo = animateLogo();

        replay = () => {
            title.restart();
            logo.restart();
        };

        return () => {
            replay = null;
        };
    }, root.value);
});

onUnmounted(() => media?.revert());
</script>
```

La directiva está completa en [El título, letra a letra](#letters).

¡Y ya está!

Ahora el logo se monta pieza a pieza al entrar, se puede repetir con tantos clics como quieras sin romperse, los lectores de pantalla leen el nombre entero y quien pidió menos movimiento ve el logo quieto.
