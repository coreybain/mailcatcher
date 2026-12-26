#!/usr/bin/env python3
"""Send two booking variants to a local Mailcatcher listener.

Run with python3 examples/booking.py inside an mcatch run to isolate the pair.
Use --inbox on the regular listener to add four other Hinterland messages.
"""

import argparse
import ipaddress
import os
import smtplib
from email.message import EmailMessage
from email.policy import SMTP
from email.utils import formatdate, make_msgid
from html import escape
from pathlib import Path


def message(subject, template, tags):
    mail = EmailMessage(policy=SMTP)
    mail["From"] = "Hinterland <stay@hinterland.test>"
    mail["To"] = "alex@example.test"
    mail["Reply-To"] = "help@hinterland.test"
    mail["Subject"] = subject
    mail["Date"] = formatdate(localtime=True)
    mail["Message-ID"] = make_msgid(domain="hinterland.test")
    mail["X-Mailcatcher-Project"] = "Harbour"
    mail["X-Mailcatcher-Template"] = template
    mail["X-Mailcatcher-Tags"] = tags
    return mail


def booking(illustrated):
    if illustrated:
        variant, template = "variant-a", "booking-illustrated"
        subject, headline = "Your cabin is booked", "You’re booked, Alex."
        link, action = "http://localhost:3000/stay/2841", "View booking"
        banner = """<img src="cid:cabin" alt="Hinterland. A cabin beside an alpine lake at sunset."
                      style="display:block;width:100%;height:auto">"""
    else:
        variant, template = "variant-b", "booking-compact"
        subject, headline = "Alex, your stay is confirmed", "See you soon, Alex."
        link, action = "https://cabin.example.test/stay/2841", "Review my stay"
        banner = """<div style="padding:24px 6% 0;color:#215a55;font:700 22px Georgia,serif">
                      Hinterland</div>"""

    mail = message(subject, template, "checkout, booking, " + variant)
    mail["X-Mailcatcher-Experiment"] = "cabin-confirmation"
    background = "#fff8ee" if illustrated else "#f1f7f4"
    accent = "#102c4e" if illustrated else "#215a55"
    html = f"""<!doctype html>
<html lang="en"><body>
<div style="margin:0 auto;max-width:680px;background-color:{background};color:#0c2037;font-family:Helvetica,Arial,sans-serif">
  {banner}
  <div style="padding:24px 6% 32px">
    <h1 style="margin:0;font-family:Georgia,serif;font-size:34px;line-height:1.14;letter-spacing:-1px">{headline}</h1>
    <p style="margin:12px 0 24px;font:20px Georgia,serif">Lake Cabin &nbsp;·&nbsp; 2 nights</p>
    <p style="margin:0 0 20px;font-size:15px;line-height:1.5">Booking reference &nbsp; <strong>HL-2841</strong></p>
    <a href="{link}" style="display:inline-block;padding:14px 28px;background-color:{accent};border-radius:9px;color:white;font-weight:600;text-decoration:none">{action}</a>
  </div>
</div>
</body></html>"""
    if illustrated:
        # Deliberately omit plain text and use a localhost link for the two warnings.
        mail.set_content(html, subtype="html", cte="quoted-printable")
        mail.add_related(
            Path(__file__).with_name("cabin.jpg").read_bytes(),
            maintype="image", subtype="jpeg", disposition="inline",
            cid="<cabin>", filename="cabin.jpg",
        )
    else:
        mail.set_content(f"{headline}\nLake Cabin · 2 nights\nBooking reference HL-2841\n\n{action}\n{link}")
        mail.add_alternative(html, subtype="html", cte="quoted-printable")
    return mail


def extra_messages():
    notes = [
        ("Welcome to Hinterland", "welcome", "account, welcome",
         "Hi Alex, your account is ready. You can now save cabins and share a shortlist with your travel companions."),
        ("Getting to Lake Cabin", "directions", "guide, directions",
         "Take the gravel road past the boat ramp. Follow the blue markers to the last bend and park beside the wood shed."),
        ("Trip reminder", "reminder", "booking, reminder",
         "Lake Cabin is yours from 3 pm tomorrow. We’ve left firewood on the porch. Bring a torch for the walk down to the jetty."),
        ("Your receipt", "receipt", "checkout, receipt",
         "We received your payment of $480 for two nights at Lake Cabin. Your booking reference is HL-2841."),
    ]
    for subject, template, tags, text in notes:
        mail = message(subject, template, tags)
        mail.set_content(text)
        mail.add_alternative(f"""
            <div style="max-width:560px;margin:0 auto;padding:6%;color:#102c4e;background-color:#fff8ee">
              <strong style="font:700 20px Georgia,serif">Hinterland</strong>
              <h1 style="margin:28px 0 12px;font:700 30px Georgia,serif">{escape(subject)}</h1>
              <p style="margin:0;font-size:17px;line-height:1.6">{escape(text)}</p>
            </div>""", subtype="html", cte="quoted-printable")
        if template == "receipt":
            mail.add_attachment("Booking,Item,Nights,Amount AUD\nHL-2841,Lake Cabin,2,480.00\n",
                                subtype="csv", filename="receipt-HL-2841.csv")
        yield mail


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inbox", action="store_true", help="include a welcome, directions, reminder and receipt")
    args = parser.parse_args()
    host = os.getenv("SMTP_HOST", "127.0.0.1").strip()
    if host.lower() == "localhost":
        host = "127.0.0.1"
    try:
        address = ipaddress.ip_address(host)
        port = int(os.getenv("SMTP_PORT", "1025"))
    except ValueError:
        parser.error("Set SMTP_HOST to a loopback address and SMTP_PORT to an integer.")
    if not address.is_loopback or not 1 <= port <= 65535:
        parser.error("Only local SMTP listeners on ports 1 to 65535 are supported.")

    messages = list(extra_messages()) if args.inbox else []
    # Leave the illustrated confirmation at the top of the newest-first inbox.
    messages.extend([booking(illustrated=False), booking(illustrated=True)])
    try:
        with smtplib.SMTP(str(address), port, local_hostname="localhost", timeout=10) as smtp:
            for mail in messages:
                smtp.send_message(mail, from_addr="bounce@hinterland.test")
    except OSError as error:
        parser.exit(1, f"Could not submit mail to the local listener on port {port}. {error}\n")
    print(f"Sent {len(messages)} Harbour emails to the local listener on port {port}.")


if __name__ == "__main__":
    main()
