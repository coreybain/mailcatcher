# Let an agent read only the emails someone points at

An agent that fixes a template needs to see the email that is wrong. A reader token would show it that email and every other one in the fleet, including sign-in links, and would let it approve new devices. Agents also run in places the owner does not control, such as Claude or ChatGPT on the web, and they read text that a stranger may have written.

Give agents their own role, `fixer`. It reaches an email only through a fix request that a person made, so choosing a part of an email is also the decision to share it. The service sends a reduced copy with shortened links and without source, headers or attachment contents. The agent can change the status and the reply, and nothing else. Someone who tricks an agent through the text of an email can reach only what that person already shared.

An agent on the owner's machine reads its token from a private file. A remote one signs in with OAuth and waits for a paired device to approve a code. The web page cannot approve itself, because whoever opened it may not be the owner. The relay registers apps when they ask and does not fetch client metadata from their addresses, so a stranger cannot make it send requests.
