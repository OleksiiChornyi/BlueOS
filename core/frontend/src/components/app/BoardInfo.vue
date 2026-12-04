<template>
  <div class="board-info d-flex flex-column align-center">
    <span class="board-label">
      {{ t`BOARD` }}
    </span>
    <div class="d-flex align-center">
      <span class="board-name">
        {{ hostname || '...' }}
      </span>
      <v-btn
        v-tooltip="copied ? t`Copied` : t`Copy board name`"
        :disabled="!hostname"
        icon
        x-small
        class="ml-1"
        @click="copy"
      >
        <v-icon small>
          {{ copied ? 'mdi-check' : 'mdi-content-copy' }}
        </v-icon>
      </v-btn>
    </div>
  </div>
</template>

<script lang="ts">
import Vue from 'vue'

import { copyToClipboard } from '@/cosmos'
import beacon from '@/store/beacon'

export default Vue.extend({
  name: 'BoardInfo',
  data() {
    return {
      copied: false,
      copied_timeout: undefined as ReturnType<typeof setTimeout> | undefined,
    }
  },
  computed: {
    hostname(): string {
      return beacon.hostname
    },
  },
  mounted() {
    beacon.registerBeaconListener(this)
  },
  beforeDestroy() {
    clearTimeout(this.copied_timeout)
  },
  methods: {
    async copy(): Promise<void> {
      this.copied = await copyToClipboard(this.hostname)
      clearTimeout(this.copied_timeout)
      this.copied_timeout = setTimeout(() => { this.copied = false }, 2000)
    },
  },
})
</script>

<style scoped>
.board-info {
  margin: 4px 0 8px;
}

.board-label {
  font-size: 75%;
  letter-spacing: 0.05em;
  opacity: 0.6;
}

.board-name {
  font-weight: 700;
}
</style>
