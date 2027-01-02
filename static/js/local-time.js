// Shows each <local-time datetime="2027-10-14T23:00:00Z"> in the viewer's own zone. Without
// this script the element shows the text the server wrote: the date in the event's zone.
// It is a custom element, so it also works on content htmx swaps in.
customElements.define("local-time", class extends HTMLElement {
  connectedCallback() {
    const when = new Date(this.getAttribute("datetime"));
    if (Number.isNaN(when.getTime())) return;
    const format = new Intl.DateTimeFormat(undefined, { dateStyle: "long", timeStyle: "short" });
    this.textContent = format.format(when);
  }
});
