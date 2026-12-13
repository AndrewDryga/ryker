/* Search for "Things to ask". The field is built here rather than written
   into the page, so a reader without this script never meets a search box
   that does nothing: every request is still on the page, and the contents
   list still jumps between parts.

   Each word typed must appear in a request or its topic's name. A topic with
   no match hides, and so does a part once all its topics have, along with
   its link in the contents, so the page never lists a heading it has hidden.
   Part names are not searched: every request under "Code" would match "code". */
(function () {
  "use strict";

  var slice = function (list) { return Array.prototype.slice.call(list); };
  var main = document.querySelector(".doc");
  var groups = slice(document.querySelectorAll(".doc .asks"));
  if (!main || !groups.length) return;

  var fold = function (text) {
    return text.toLowerCase().replace(/[’']/g, "").replace(/[^a-z0-9]+/g, " ").trim();
  };
  var linksTo = function (heading) {
    return heading && heading.id ? slice(document.querySelectorAll(
      '.toc a[href="#' + heading.id + '"], .doc-toc a[href="#' + heading.id + '"]')) : [];
  };

  var total = 0;
  var topics = groups.map(function (group) {
    var heading = group.querySelector("h2, h3");
    var name = heading ? heading.textContent : "";
    var rows = slice(group.querySelectorAll(".ask-list > li")).map(function (row) {
      total += 1;
      return { row: row, words: fold(name + " " + row.textContent) };
    });
    return { group: group, rows: rows, links: linksTo(heading) };
  });
  var parts = slice(document.querySelectorAll(".doc .ask-part")).map(function (part) {
    return { part: part, groups: slice(part.querySelectorAll(".asks")), links: linksTo(part.querySelector("h2")) };
  });
  var contents = Array.prototype.slice.call(document.querySelectorAll(".toc, .doc-toc"));

  var search = document.createElement("div");
  search.className = "ask-search";
  search.setAttribute("role", "search");

  var field = document.createElement("label");
  field.className = "ask-field";
  var name = document.createElement("span");
  name.className = "vh";
  name.textContent = "Search requests";
  var icon = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  icon.setAttribute("width", "20");
  icon.setAttribute("height", "20");
  icon.setAttribute("viewBox", "0 0 24 24");
  icon.setAttribute("fill", "none");
  icon.setAttribute("stroke", "currentColor");
  icon.setAttribute("stroke-width", "1.8");
  icon.setAttribute("stroke-linecap", "round");
  icon.setAttribute("aria-hidden", "true");
  icon.innerHTML = '<circle cx="10.5" cy="10.5" r="6.5"/><path d="m15.5 15.5 5 5"/>';
  var input = document.createElement("input");
  input.type = "search";
  input.autocomplete = "off";
  input.spellcheck = false;
  input.placeholder = "Search requests";
  field.appendChild(name);
  field.appendChild(icon);
  field.appendChild(input);

  var line = document.createElement("div");
  line.className = "ask-status";
  var status = document.createElement("p");
  status.className = "ask-count";
  status.setAttribute("role", "status");
  var clear = document.createElement("button");
  clear.type = "button";
  clear.className = "btn-quiet";
  clear.textContent = "Clear search";
  clear.hidden = true;
  line.appendChild(status);
  line.appendChild(clear);

  search.appendChild(field);
  search.appendChild(line);
  main.insertBefore(search, main.querySelector(".doc-toc") || (parts[0] ? parts[0].part : groups[0]));

  function update() {
    var query = input.value.trim();
    var words = fold(query).split(" ").filter(Boolean);
    var shown = 0;
    topics.forEach(function (topic) {
      var visible = 0;
      topic.rows.forEach(function (item) {
        var match = words.every(function (word) { return item.words.indexOf(word) !== -1; });
        item.row.hidden = !match;
        if (match) visible += 1;
      });
      topic.group.hidden = visible === 0;
      topic.links.forEach(function (link) { link.parentNode.hidden = visible === 0; });
      shown += visible;
    });
    parts.forEach(function (item) {
      var empty = item.groups.every(function (group) { return group.hidden; });
      item.part.hidden = empty;
      item.links.forEach(function (link) { link.parentNode.hidden = empty; });
    });
    contents.forEach(function (list) { list.hidden = shown === 0; });
    if (!query) status.textContent = "";
    else if (shown) status.textContent = shown + " of " + total + " requests";
    else status.textContent = "No request matches “" + query + "”.";
    clear.hidden = !query;
  }

  input.addEventListener("input", update);
  input.addEventListener("keydown", function (event) {
    if (event.key === "Escape" && input.value) {
      event.preventDefault();
      input.value = "";
      update();
    }
  });
  clear.addEventListener("click", function () {
    input.value = "";
    update();
    input.focus();
  });
})();
