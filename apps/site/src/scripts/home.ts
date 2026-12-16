function select(buttons: NodeListOf<HTMLButtonElement>, attr: string, value: string) {
  for (const button of buttons) {
    button.setAttribute("aria-pressed", button.dataset[attr] === value ? "true" : "false");
  }
}

const examples = document.querySelectorAll<HTMLButtonElement>("[data-example]");
const panels = document.querySelectorAll<HTMLElement>("[data-panel]");

for (const button of examples) {
  button.addEventListener("click", () => {
    const id = button.dataset.example ?? "";
    select(examples, "example", id);
    for (const panel of panels) {
      panel.hidden = panel.dataset.panel !== id;
    }
  });
}

const steps = document.querySelectorAll<HTMLButtonElement>("button[data-step]");
const diagram = document.querySelector<HTMLElement>("[data-diagram]");

for (const button of steps) {
  button.addEventListener("click", () => {
    const id = button.dataset.step ?? "0";
    select(steps, "step", id);
    if (diagram) diagram.dataset.step = id;
  });
}
