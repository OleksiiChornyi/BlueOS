<template>
  <v-app class="dark-background">
    <v-main>
      <v-container class="fill-height d-flex justify-center align-center">
        <v-card
          class="rounded-xl pa-6"
          width="380"
        >
          <div class="d-flex justify-center mb-6">
            <ugv-logo />
          </div>
          <p
            v-if="mode === 'setup'"
            class="text-center text-body-2 mb-6"
          >
            {{ t`Create the operator account. It is required to open this page from any device.` }}
          </p>
          <v-form @submit.prevent="submit">
            <v-text-field
              v-model="username"
              :label="t`Username`"
              prepend-inner-icon="mdi-account"
              autocomplete="username"
              outlined
              dense
            />
            <v-text-field
              v-model="password"
              :label="mode === 'password' ? t`Current password` : t`Password`"
              prepend-inner-icon="mdi-lock"
              type="password"
              :autocomplete="mode === 'setup' ? 'new-password' : 'current-password'"
              outlined
              dense
              autofocus
            />
            <v-text-field
              v-if="mode === 'password'"
              v-model="new_password"
              :label="t`New password`"
              prepend-inner-icon="mdi-lock-reset"
              type="password"
              autocomplete="new-password"
              outlined
              dense
            />
            <v-text-field
              v-if="mode !== 'login'"
              v-model="password_confirmation"
              :label="mode === 'setup' ? t`Repeat password` : t`Repeat new password`"
              :hint="t`At least ${minimum_password_length} characters`"
              prepend-inner-icon="mdi-lock-reset"
              type="password"
              autocomplete="new-password"
              outlined
              dense
            />
            <v-alert
              v-if="message"
              :type="message_type"
              dense
              text
            >
              {{ message }}
            </v-alert>
            <v-btn
              type="submit"
              color="primary"
              block
              :loading="loading"
              :disabled="!can_submit"
            >
              {{ submit_label }}
            </v-btn>
            <v-btn
              v-if="mode !== 'setup'"
              class="mt-3"
              text
              small
              block
              @click="toggleChangePassword"
            >
              {{ mode === 'password' ? t`Back to login` : t`Change password` }}
            </v-btn>
          </v-form>
        </v-card>
      </v-container>
    </v-main>
  </v-app>
</template>

<script lang="ts">
import { AxiosError } from 'axios'
import { t } from 'ttag'
import Vue from 'vue'

import PROJECT_NAME from '@/branding'
import UgvLogo from '@/components/app/UgvLogo.vue'
import { changePassword, createAccount, login } from '@/libs/auth'

const MINIMUM_PASSWORD_LENGTH = 6

export default Vue.extend({
  name: 'LoginView',
  components: {
    UgvLogo,
  },
  props: {
    configured: {
      type: Boolean,
      default: true,
    },
  },
  data() {
    return {
      mode: (this.configured ? 'login' : 'setup') as 'login' | 'password' | 'setup',
      username: 'operator',
      password: '',
      new_password: '',
      password_confirmation: '',
      minimum_password_length: MINIMUM_PASSWORD_LENGTH,
      loading: false,
      message: '',
      message_type: 'error' as 'error' | 'success',
    }
  },
  computed: {
    chosen_password(): string {
      return this.mode === 'setup' ? this.password : this.new_password
    },
    can_submit(): boolean {
      if (!this.username || !this.password) {
        return false
      }
      if (this.mode === 'login') {
        return true
      }
      return this.chosen_password.length >= MINIMUM_PASSWORD_LENGTH
        && this.chosen_password === this.password_confirmation
    },
    submit_label(): string {
      if (this.mode === 'setup') {
        return t`Create account`
      }
      return this.mode === 'password' ? t`Change password` : t`Log in`
    },
  },
  created() {
    this.$vuetify.theme.dark = true
    document.title = PROJECT_NAME
  },
  methods: {
    toggleChangePassword(): void {
      this.mode = this.mode === 'password' ? 'login' : 'password'
      this.message = ''
    },
    errorMessage(error: AxiosError): string {
      switch (error.response?.status) {
        case 401:
          return t`Wrong username or password.`
        case 409:
          return t`The operator account already exists, log in with it.`
        case 429:
          return t`Too many failed attempts, try again in a few minutes.`
        default:
          return t`Could not reach the vehicle, try again.`
      }
    },
    async submit(): Promise<void> {
      if (!this.can_submit) {
        return
      }
      this.loading = true
      this.message = ''
      try {
        if (this.mode === 'password') {
          await changePassword(this.username, this.password, this.new_password)
          this.mode = 'login'
          this.password = ''
          this.new_password = ''
          this.password_confirmation = ''
          this.message_type = 'success'
          this.message = t`Password changed, log in with the new password.`
          return
        }
        if (this.mode === 'setup') {
          await createAccount(this.username, this.password)
        } else {
          await login(this.username, this.password)
        }
        window.location.reload()
      } catch (error) {
        if ((error as AxiosError).response?.status === 409) {
          this.mode = 'login'
        }
        this.message_type = 'error'
        this.message = this.errorMessage(error as AxiosError)
      } finally {
        this.loading = false
      }
    },
  },
})
</script>
