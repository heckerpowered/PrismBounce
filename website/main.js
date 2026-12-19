const nav = document.querySelector('nav');
const menu = nav.querySelector('.menu');
const links = [...nav.querySelectorAll('#links a[href^="#"]')];
const sections = links.map(link => document.querySelector(link.hash));

function setMenuOpen(open) {
  if (menu.getAttribute('aria-expanded') === String(open)) return;
  menu.setAttribute('aria-expanded', String(open));
  menu.querySelector('path').setAttribute('d', open ? 'M5 5l14 14M5 19 19 5' : 'M3 8h18M3 16h18');
}

menu.hidden = false;
menu.addEventListener('click', () => setMenuOpen(menu.getAttribute('aria-expanded') !== 'true'));
nav.addEventListener('click', event => {
  if (event.target.closest('a')) setMenuOpen(false);
});
nav.addEventListener('keydown', event => {
  if (event.key === 'Escape' && menu.getAttribute('aria-expanded') === 'true') {
    setMenuOpen(false);
    menu.focus();
  }
});
document.addEventListener('pointerdown', event => {
  if (!nav.contains(event.target)) setMenuOpen(false);
});
nav.addEventListener('focusout', event => {
  if (event.relatedTarget && !nav.contains(event.relatedTarget)) setMenuOpen(false);
});

function updateNavigation() {
  const bottom = window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 2;
  const threshold = nav.offsetHeight + 1;
  let current = 0;
  for (let i = 1; i < sections.length; i++) {
    if (bottom || sections[i].getBoundingClientRect().top <= threshold) current = i;
  }
  if (links[current].hasAttribute('aria-current')) return;
  for (const link of links) link.removeAttribute('aria-current');
  links[current].setAttribute('aria-current', 'location');
}

window.addEventListener('scroll', updateNavigation, { passive: true });
window.addEventListener('resize', updateNavigation);
updateNavigation();

const choices = document.querySelector('.choices');
const comparison = document.querySelector('.comparison');
const slider = comparison.querySelector('input');

function selectComparison(selected) {
  for (const button of choices.querySelectorAll('button')) {
    const active = button === selected;
    button.setAttribute('aria-pressed', String(active));
    document.getElementById(button.getAttribute('aria-controls')).hidden = !active;
  }
  slider.setAttribute('aria-describedby', selected.getAttribute('aria-controls'));
}

function updateSplit() {
  comparison.style.setProperty('--split', slider.value + '%');
  slider.setAttribute('aria-valuetext', `左侧 ${slider.value}%，右侧 ${100 - slider.valueAsNumber}%`);
}

choices.addEventListener('click', event => {
  const button = event.target.closest('button');
  if (button) selectComparison(button);
});
slider.addEventListener('input', updateSplit);

selectComparison(choices.querySelector('[aria-pressed="true"]'));
updateSplit();
comparison.classList.add('enhanced');
choices.hidden = false;
comparison.querySelector('.divider').hidden = false;
document.querySelector('.hint').hidden = false;
