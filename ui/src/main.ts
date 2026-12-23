import { mount } from "svelte";
import App from "./App.svelte";
import "./app.css";
import "./lib/keyboard.svelte";

mount(App, { target: document.getElementById("app")! });
