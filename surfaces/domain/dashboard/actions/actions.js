// Actions: every capture on one page, as in the Helm app. This page cannot capture yet, and says so
// instead of doing nothing.
import {mountTabs} from '/dashboard/shared.js';

const said = document.getElementById('action-note');
document.querySelectorAll('.d-actions button').forEach((button) => button.addEventListener('click', () => {
  said.textContent = `${button.dataset.action} from this page is not connected yet. Use the Helm app.`;
}));

mountTabs('actions');
