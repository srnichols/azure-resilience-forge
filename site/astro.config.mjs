// @ts-check
import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import starlightImageZoom from 'starlight-image-zoom';
import starlightLinksValidator from 'starlight-links-validator';
import starlightSidebarTopics from 'starlight-sidebar-topics';

// GitHub Pages project site. Override both values when the site moves to another host.
const site = process.env.SITE_URL ?? 'https://srnichols.github.io';
const base = process.env.SITE_BASE ?? '/azure-resilience-forge';
const repositoryUrl = 'https://github.com/srnichols/azure-resilience-forge';

export default defineConfig({
	site,
	base,
	trailingSlash: 'always',
	integrations: [
		starlight({
			title: 'Azure Resilience Forge',
			description:
				'A free community harness and dashboard, planned as open source, that proves Azure workloads can be recovered: isolated recovery drills, measured RTO and RPO, malware-checked restores, and signed evidence.',
			logo: { src: './src/assets/forge-mark.svg' },
			favicon: '/favicon.svg',
			social: [{ icon: 'github', label: 'GitHub', href: repositoryUrl }],
			editLink: { baseUrl: `${repositoryUrl}/edit/main/site/` },
			customCss: ['./src/styles/fluent-theme.css'],
			components: {
				Footer: './src/components/Footer.astro',
				SocialIcons: './src/components/HeaderLinks.astro',
			},
			head: [{ tag: 'meta', attrs: { name: 'theme-color', content: '#0f6cbd' } }],
			credits: false,
			plugins: [
				starlightLinksValidator(),
				starlightImageZoom(),
				starlightSidebarTopics([
					{
						label: 'Forge Manual',
						link: '/manual/',
						icon: 'open-book',
						items: [
							{ label: 'Welcome', slug: 'manual' },
							{ label: 'Foundations', items: [{ autogenerate: { directory: 'manual/foundations' } }] },
							{ label: 'Get started', items: [{ autogenerate: { directory: 'manual/get-started' } }] },
							{ label: 'Deploy', items: [{ autogenerate: { directory: 'manual/deploy' } }] },
							{ label: 'Operate', items: [{ autogenerate: { directory: 'manual/operate' } }] },
							{ label: 'Drills and recovery', items: [{ autogenerate: { directory: 'manual/recovery' } }] },
							{ label: 'Extend', items: [{ autogenerate: { directory: 'manual/extend' } }] },
							{ label: 'Reference', items: [{ autogenerate: { directory: 'manual/reference' } }] },
						],
					},
					{
						label: 'Architecture Center',
						link: '/architecture/',
						icon: 'puzzle',
						items: [
							{ label: 'Overview', slug: 'architecture' },
							{ label: 'Foundation', items: [{ autogenerate: { directory: 'architecture/foundation' } }] },
							{ label: 'Recovery patterns', items: [{ autogenerate: { directory: 'architecture/patterns' } }] },
							{ label: 'Platform', items: [{ autogenerate: { directory: 'architecture/platform' } }] },
							{ label: 'Reference', items: [{ autogenerate: { directory: 'architecture/reference' } }] },
						],
					},
				]),
			],
		}),
	],
});
