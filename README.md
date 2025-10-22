# HNG FastAPI Application 

This is a simple FastAPI application deployed on an Azure Virtual Machine as part of the **HNG DevOps Stage 1 task**. The application includes a basic API endpoint and is configured for deployment with systemd, Nginx (optional), and Uvicorn.

---

##  Features

- FastAPI backend
- Uvicorn ASGI server
- Docker (optional)
- Deployed on Azure Virtual Machine (Linux)
- GitHub integrated CI/CD (via manual bash deployment script)

---

##  Tech Stack

| Component        | Technology     |
|------------------|----------------|
| Framework        | FastAPI        |
| Language         | Python 3.10+   |
| Web Server       | Uvicorn        |
| Deployment OS    | Ubuntu (Azure VM) |
| Version Control  | Git & GitHub   |

---

##  Run Locally

Clone the project:

```bash
git clone https://github.com/princeosi744/hng-fastapi-app.git
cd hng-fastapi-app
