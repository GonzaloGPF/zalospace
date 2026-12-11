<script setup>
import AppSocialLinks from '@/Components/core/AppSocialLinks.vue'
</script>
<template>
  <footer
    class="flex justify-center mt-16 px-6 sm:items-center sm:justify-between w-full max-w-7xl mb-3"
  >
    <div
      class="text-center text-sm text-gray-500 dark:text-gray-400 sm:text-left"
    >
      <AppSocialLinks />
    </div>

    <div
      class="ml-4 text-center text-sm text-gray-500 dark:text-gray-400 sm:text-right sm:ml-0"
    >
      {{ $page.props.appName }} © 2016
    </div>
  </footer>
</template>
