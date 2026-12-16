const steps = Array.from(document.querySelectorAll(".steps button"));
const panel = document.getElementById("panel");
const caption = document.getElementById("caption");
const feedback = document.getElementById("feedback");
const prev = document.getElementById("prev");
const next = document.getElementById("next");
const reduced = window.matchMedia("(prefers-reduced-motion: reduce)");
let current = 0;

function select(index) {
  current = index;
  steps.forEach((button, i) => button.setAttribute("aria-pressed", String(index === i)));
  prev.disabled = index === 0;
  const replay = index === steps.length - 1;
  next.title = replay ? "重新演示" : "下一步";
  next.setAttribute("aria-label", next.title);
  next.querySelector("img").src = replay ? "assets/rotate-ccw.svg" : "assets/arrow-right.svg";
  panel.src = `assets/live-${index}.png`;
  panel.alt = `Live 输入条：${steps[index].querySelector("strong").textContent}`;
  caption.textContent = steps[index].dataset.caption;
  feedback.textContent = caption.textContent;
  if (panel.getBoundingClientRect().top < 0) {
    panel.scrollIntoView({block: "center", behavior: reduced.matches ? "instant" : "smooth"});
  }
}

steps.forEach((button, i) => button.addEventListener("click", () => select(i)));
prev.addEventListener("click", () => select(current - 1));
next.addEventListener("click", () => select((current + 1) % steps.length));

document.querySelectorAll(".command button").forEach(button => {
  const icon = button.querySelector("img");
  const title = button.title;
  let timer;
  button.addEventListener("click", async () => {
    const code = button.parentElement.querySelector("code");
    try {
      await navigator.clipboard.writeText(code.textContent);
      icon.src = "assets/check.svg";
      button.title = "已复制";
    } catch {
      window.getSelection().selectAllChildren(code);
      button.title = "命令已选中";
    }
    feedback.textContent = button.title;
    clearTimeout(timer);
    timer = setTimeout(() => {
      icon.src = "assets/copy.svg";
      button.title = title;
    }, 1800);
  });
});
