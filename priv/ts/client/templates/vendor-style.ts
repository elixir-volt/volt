// The CSS a pre-bundled package module compiles to. A pre-bundle has no
// stylesheet, so the module adds its CSS to the page when it runs.
if (typeof document !== 'undefined') {
  const style = document.createElement('style')
  style.setAttribute('data-volt-id', $id)
  style.textContent = $css
  document.head.appendChild(style)
}
