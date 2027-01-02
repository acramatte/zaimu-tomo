export function initYearInReview() {
  const story = document.getElementById("story")
  if (!story) return

  const chapters = [...story.querySelectorAll(".chapter")]
  const nav = story.querySelector("nav")
  const prev = story.querySelector("#prev")
  const next = story.querySelector("#next")
  const motion = story.querySelector("#motion")
  let current = 0

  function go(index) {
    if (index < 0 || index >= chapters.length) return
    current = index
    chapters.forEach((chapter, i) => {
      chapter.hidden = i !== index
      nav.children[i].setAttribute("aria-current", i === index)
      nav.children[i].classList.toggle("past", i < index)
    })
    story.dataset.palette = chapters[index].dataset.palette
    story.querySelector("#counter").textContent = `${index + 1} / ${chapters.length}`
    prev.disabled = index === 0
    next.textContent = index === 0 ? "Explore →" : index === chapters.length - 1 ? "Start again ↺" : "Next →"
  }

  chapters.forEach((chapter, i) => {
    const button = document.createElement("button")
    button.title = chapter.querySelector(".kicker").textContent.trim()
    button.setAttribute("aria-label", `${i + 1}. ${button.title}`)
    button.onclick = () => go(i)
    nav.appendChild(button)
  })
  go(0)
  prev.onclick = () => go(current - 1)
  next.onclick = () => go((current + 1) % chapters.length)
  motion.onclick = () => {
    const still = story.classList.toggle("still")
    motion.setAttribute("aria-pressed", !still)
    motion.title = still ? "Enable animations" : "Disable animations"
  }

  const bars = story.querySelectorAll("[data-month]")
  for (const bar of bars) {
    bar.onclick = () => {
      bars.forEach(item => item.setAttribute("aria-pressed", item === bar))
      story.querySelector(".readout span").textContent = bar.dataset.month
      story.querySelector(".readout strong").textContent = bar.dataset.amount
    }
  }

  document.addEventListener("keydown", e => {
    if (e.altKey || e.metaKey || e.ctrlKey || e.target.matches("select")) return
    if (e.key === "ArrowRight") go(current + 1)
    if (e.key === "ArrowLeft") go(current - 1)
  })
  let start
  story.addEventListener("touchstart", e => { start = e.touches[0] }, {passive: true})
  story.addEventListener("touchend", e => {
    if (!start) return
    const touch = e.changedTouches[0]
    const dx = touch.clientX - start.clientX
    if (Math.abs(dx) > 48 && Math.abs(dx) > Math.abs(touch.clientY - start.clientY) * 1.5) {
      go(current - Math.sign(dx))
    }
    start = null
  }, {passive: true})
}
