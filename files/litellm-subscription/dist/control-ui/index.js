// The page of the Control UI tab "Subscription login": the link where the
// operator signs in again to the subscription behind the LiteLLM models. It
// reads the link from the gateway method litellm-subscription.login and is
// built from the classes of the Control UI itself.
const element = (name, properties = {}, children = []) => {
  const node = Object.assign(document.createElement(name), properties)
  node.append(...children)
  return node
}

const mountLogin = (container, initialContext) => {
  const { host, signal } = initialContext
  const status = element("p", { className: "card-sub", textContent: "Loading the sign-in link from the gateway." }, [])
  status.setAttribute("role", "status")
  const section = element("section", { className: "card litellm-subscription-login" }, [
    element("h1", { className: "card-title", textContent: "Subscription login" }),
    element("p", {
      className: "card-sub",
      textContent:
        "LiteLLM subscription models use a provider account. If a model fails because that sign-in has expired, use the link below to sign in again.",
    }),
    status,
  ])
  container.replaceChildren(section)

  host
    .request("litellm-subscription.login", {})
    .then(({ url }) => {
      if (signal.aborted) return
      const link = element("a", { className: "btn primary", href: url, target: "_blank", rel: "noopener noreferrer", textContent: "Sign in at LiteLLM" })
      const address = element("p", { className: "card-sub" }, [element("code", { textContent: url })])
      status.replaceWith(element("p", {}, [link]), address)
    })
    .catch((error) => {
      if (signal.aborted) return
      const reason = error?.message ?? String(error)
      status.setAttribute("role", "alert")
      status.textContent = `Could not load the sign-in link from the gateway: ${host.redact ? host.redact(reason) : reason}`
    })

  return {
    dispose() {
      container.replaceChildren()
    },
  }
}

export default {
  id: "litellm-subscription",
  activate(host) {
    return host.ui.registerPage({ id: "login", label: "Subscription login", mount: mountLogin })
  },
}
