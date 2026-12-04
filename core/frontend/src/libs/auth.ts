import axios, { AxiosError, AxiosInstance } from 'axios'

const API_URL = '/auth/v1.0'

export interface AuthStatus {
  enabled: boolean
  configured: boolean
  authenticated: boolean
  username: string | null
}

export async function fetchAuthStatus(): Promise<AuthStatus | undefined> {
  try {
    const response = await axios.get(`${API_URL}/status`, { timeout: 5000 })
    return response.data as AuthStatus
  } catch (error) {
    // Without an answer the interface opens, protected requests still need a session
    console.warn('Could not fetch authentication status:', error)
    return undefined
  }
}

export async function createAccount(username: string, password: string): Promise<void> {
  await axios.post(`${API_URL}/setup`, { username, password }, { timeout: 10000 })
}

export async function login(username: string, password: string): Promise<void> {
  await axios.post(`${API_URL}/login`, { username, password }, { timeout: 10000 })
}

export async function logout(): Promise<void> {
  try {
    await axios.post(`${API_URL}/logout`, undefined, { timeout: 5000 })
  } finally {
    window.location.replace('/')
  }
}

export async function changePassword(username: string, current_password: string, new_password: string): Promise<void> {
  await axios.put(`${API_URL}/password`, { username, current_password, new_password }, { timeout: 10000 })
}

let checking_session = false

async function reloadIfSessionExpired(): Promise<void> {
  if (checking_session) {
    return
  }
  checking_session = true
  try {
    const status = await fetchAuthStatus()
    if (status?.enabled && !status.authenticated) {
      window.location.reload()
    }
  } finally {
    checking_session = false
  }
}

export function reloadOnExpiredSession(...instances: AxiosInstance[]): void {
  for (const instance of instances) {
    instance.interceptors.response.use(undefined, (error: AxiosError) => {
      if (error.response?.status === 401) {
        reloadIfSessionExpired()
      }
      return Promise.reject(error)
    })
  }
}
