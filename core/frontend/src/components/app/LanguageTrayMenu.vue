<template>
  <v-menu
    offset-y
    left
  >
    <template #activator="{ on, attrs }">
      <v-card
        id="language-tray-menu-button"
        v-tooltip="t`Change interface language`"
        class="d-flex flex-column align-center px-1"
        elevation="0"
        color="transparent"
        v-bind="attrs"
        v-on="on"
      >
        <v-icon color="white">
          mdi-translate
        </v-icon>
        <span class="language-code">{{ current_code }}</span>
      </v-card>
    </template>
    <v-list dense>
      <v-list-item
        v-for="language in languages"
        :key="language.id"
        :input-value="language.id === settings.language"
        @click="settings.setLanguage(language.id)"
      >
        <v-list-item-title>{{ language.name }}</v-list-item-title>
      </v-list-item>
    </v-list>
  </v-menu>
</template>

<script lang="ts">
import Vue from 'vue'

import { available_languages } from '@/i18n'
import settings from '@/libs/settings'

export default Vue.extend({
  name: 'LanguageTrayMenu',
  data: () => ({
    settings,
    languages: available_languages,
  }),
  computed: {
    current_code(): string {
      return settings.language.split('_')[0].toUpperCase()
    },
  },
})
</script>

<style scoped>
.language-code {
  color: white;
  font-size: 11px;
  line-height: 1;
}
</style>
