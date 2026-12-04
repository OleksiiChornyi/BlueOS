<template>
  <div class="ugv-logo d-flex align-center">
    <svg
      class="ugv-logo-icon"
      viewBox="0 0 64 52"
      xmlns="http://www.w3.org/2000/svg"
      aria-hidden="true"
    >
      <g
        fill="none"
        :stroke="color"
        stroke-width="5.5"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <line x1="32" y1="5" x2="32" y2="13" />
        <rect x="5" y="13" width="54" height="22" rx="7" />
        <circle cx="19" cy="42" r="6.5" />
        <circle cx="45" cy="42" r="6.5" />
        <line x1="25.5" y1="42" x2="38.5" y2="42" />
      </g>
      <circle cx="32" cy="4.5" r="4" :fill="color" />
    </svg>
    <div class="ugv-logo-text">
      <div class="ugv-logo-title">
        UGV
      </div>
      <div class="ugv-logo-subtitle" :style="{ color }">
        CONTROL
      </div>
    </div>
  </div>
</template>

<script lang="ts">
import Vue from 'vue'

import { UGV_GREEN_PALE } from '@/style/colors/ugv'

export default Vue.extend({
  name: 'UgvLogo',
  data() {
    return {
      color: UGV_GREEN_PALE,
    }
  },
})
</script>

<style scoped>
.ugv-logo {
  gap: 12px;
  user-select: none;
}

.ugv-logo-icon {
  width: 56px;
  height: 46px;
  flex-shrink: 0;
}

.ugv-logo-text {
  line-height: 1;
}

.ugv-logo-title {
  color: #fff;
  font-size: 26px;
  font-weight: 800;
  letter-spacing: 0.02em;
}

.ugv-logo-subtitle {
  margin-top: 4px;
  font-size: 13px;
  font-weight: 400;
  letter-spacing: 0.32em;
}
</style>
