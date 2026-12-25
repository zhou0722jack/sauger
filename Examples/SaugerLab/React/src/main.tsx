import React,{useState} from 'react'
import {createRoot} from 'react-dom/client'
import './style.css'
function Counter(){
  const [n,set]=useState<number>(41)
  return <button onClick={()=>set(n+1)}>React · {n}</button>
}
createRoot(document.getElementById('root')!).render(<Counter />)
