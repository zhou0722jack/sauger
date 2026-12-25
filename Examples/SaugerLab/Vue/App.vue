<script setup lang="ts">
import {ref} from 'vue'
const n=ref<number>(41)
</script>
<template><button @click="n++">Vue · {{n}}</button></template>
<style scoped>button{margin:30px;background:#225642;color:white;font-size:32px;padding:24px;border-radius:16px;border:0}</style>
