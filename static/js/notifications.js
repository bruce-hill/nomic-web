import {$, element} from "./dom.js";
import {on} from "./events.js";
import {send} from "./connection.js";
import {withReferences} from "./format.js";
import {openMenu} from "./menus.js";
import {fullTitle} from "./refs.js";
import {threadAddress} from "./messages.js";

// Notifications tell you about things that you engaged with, like a reply in your post
// (see rules/21-notifications.nom). The bell in the header shows how many notifications
// you haven't read, and opens the list. Opening the list marks the notifications as read.
// Clicking a notification opens the thread of the reference that the notification is
// about, or the reference's menu if the reference has no thread.

const dialog = $("notifications");
// The notifications as the server sent them, newest first. The format is {id, text, ref,
// time, unread}.
let list = [];

function setNotifications(notifications, unread) {
  list = Array.isArray(notifications) ? notifications : [];
  const count = Number.isInteger(unread) ? unread : 0;
  const badge = $("unread");
  badge.textContent = count > 99 ? "99+" : String(count);
  badge.classList.toggle("hidden", count === 0);
  $("open-notifications").title = count ? `Notifications (${count} unread)` : "Notifications";
  if (dialog.open) showList();
}

function openNotification(item, button) {
  dialog.close();
  if (fullTitle(item.ref) !== undefined) location.hash = threadAddress(item.ref);
  else openMenu(item.ref, button);
}

function showList() {
  if (!list.length) return $("notification-list").replaceChildren(element("p", "empty", "You have no notifications."));
  $("notification-list").replaceChildren(...list.map((item) => {
    const row = element("button", "notification" + (item.unread ? " unread" : ""));
    row.type = "button";
    row.append(...withReferences(item.text));
    row.addEventListener("click", () => openNotification(item, row));
    return row;
  }));
}

// Show the list, and then mark the notifications as read up to the newest one
function open() {
  showList();
  dialog.showModal();
  if (list.length && list[0].unread) send(`mark notifications read up to (Notification ${list[0].id})`);
}

export function initNotifications() {
  on("notifications", (msg) => setNotifications(msg.notifications, msg.unread));
  $("open-notifications").addEventListener("click", open);
  $("close-notifications").addEventListener("click", () => dialog.close());
}
