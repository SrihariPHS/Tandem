// Shows, rather than claims, that work carries on while the phone is away.
export function start() {
  const button = document.querySelector("[data-signal]"), note = document.querySelector("[data-note]"), phone = document.querySelector("[data-run=phone]"), computer = document.querySelector("[data-run=computer]");
  const pre = (r) => r.querySelector("pre");
  const lines = ["$ ./backup photos"], total = 240;
  let n = 0, away = false, timer;
  const show = () => { pre(computer).textContent = lines.slice(-6).join("\n"); if (!away) pre(phone).textContent = lines.slice(-6).join("\n"); };
  const tick = () => {
    if (n >= total) { n = 0; lines.length = 1; }
    n += 8;
    lines.push(`copied ${String(n).padStart(3)} of ${total}`);
    show();
  };
  button.addEventListener("click", () => {
    away = !away;
    phone.classList.toggle("away", away);
    phone.querySelector("h3 span").textContent = away ? "No signal" : "Connected";
    button.textContent = away ? "Bring the signal back" : "Lose the signal";
    note.textContent = away ? "The phone has stopped. The computer hasn’t." : "The phone caught up with everything it missed.";
    show();
  });
  for (let i = 0; i < 5; i++) tick();
  // Runs only while on screen.
  new IntersectionObserver(([e]) => {
    clearInterval(timer);
    if (e.isIntersecting && !matchMedia("(prefers-reduced-motion: reduce)").matches) timer = setInterval(tick, 900);
  }).observe(computer);
}
