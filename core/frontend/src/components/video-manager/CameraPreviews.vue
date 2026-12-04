<template>
  <div class="camera-previews">
    <div
      v-if="streams.length === 0"
      class="camera-empty text-center"
    >
      {{ t`No video streams configured` }}
    </div>
    <div
      v-else
      class="camera-grid"
      :style="grid_style"
    >
      <camera-preview-tile
        v-for="stream in streams"
        :key="stream.id"
        :stream="stream"
      />
    </div>
  </div>
</template>

<script lang="ts">
import Vue, { PropType } from 'vue'

import { StreamStatus } from '@/types/video'

import CameraPreviewTile from './CameraPreviewTile.vue'

export default Vue.extend({
  name: 'CameraPreviews',
  components: {
    CameraPreviewTile,
  },
  props: {
    streams: {
      type: Array as PropType<StreamStatus[]>,
      required: true,
    },
  },
  computed: {
    grid_style(): Record<string, string> {
      const columns = this.streams.length === 1 ? 1 : 2
      const rows = Math.ceil(this.streams.length / columns)
      return {
        gridTemplateColumns: `repeat(${columns}, minmax(0, 1fr))`,
        gridTemplateRows: `repeat(${rows}, minmax(0, 1fr))`,
      }
    },
  },
})
</script>

<style scoped>
.camera-previews {
  height: 100%;
  padding: 0 0 12px;
}

.camera-grid {
  display: grid;
  gap: 8px;
  height: 100%;
}

.camera-empty {
  display: flex;
  align-items: center;
  justify-content: center;
  height: 100%;
  opacity: 0.5;
}
</style>
